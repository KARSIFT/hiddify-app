import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/core/db/db.dart';

import 'package:hiddify/core/utils/exception_handler.dart';
import 'package:hiddify/features/profile/data/aggregate_config.dart';
import 'package:hiddify/features/profile/data/profile_data_mapper.dart';
import 'package:hiddify/features/profile/data/profile_data_source.dart';
import 'package:hiddify/features/profile/data/profile_parser.dart';
import 'package:hiddify/features/profile/data/profile_path_resolver.dart';
import 'package:hiddify/features/profile/model/aggregate_profile.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/profile/model/profile_failure.dart';
import 'package:hiddify/features/profile/model/profile_sort_enum.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/hiddifycore/hiddify_core_service.dart';
import 'package:hiddify/utils/custom_loggers.dart';
import 'package:uuid/uuid.dart';

abstract interface class ProfileRepository {
  TaskEither<ProfileFailure, Unit> init();
  TaskEither<ProfileFailure, ProfileEntity?> getById(String id);
  TaskEither<ProfileFailure, Unit> setAsActive(String id);
  TaskEither<ProfileFailure, Unit> setPinned(String id, bool pinned);

  /// Saves the user's choices for the profile, without reading its configs again.
  TaskEither<ProfileFailure, Unit> setUserOverride(String id, UserOverride userOverride);
  TaskEither<ProfileFailure, Unit> deleteById(String id, bool isActive);
  Stream<Either<ProfileFailure, ProfileEntity?>> watchActiveProfile();
  Stream<Either<ProfileFailure, bool>> watchHasAnyProfile();
  Stream<Either<ProfileFailure, List<ProfileEntity>>> watchAll({
    ProfilesSort sort = ProfilesSort.lastUpdate,
    SortMode sortMode = SortMode.ascending,
  });

  /// Adds the profile at [url], or updates it when one with that URL exists. With [activate] (the user adding a
  /// profile, not an update), an existing one becomes the active profile, as a new one does. [onRetry] is told when
  /// a failed download is tried again.
  TaskEither<ProfileFailure, Unit> upsertRemote(
    String url, {
    UserOverride? userOverride,
    CancelToken? cancelToken,
    bool activate = false,
    DownloadRetryCallback? onRetry,
  });

  /// Adds [content] as a local profile; returns its id.
  TaskEither<ProfileFailure, String> addLocal(String content, {UserOverride? userOverride});
  TaskEither<ProfileFailure, Unit> offlineUpdate(ProfileEntity nProfile, String nContent);
  TaskEither<ProfileFailure, Unit> validateConfig(String path, String tempPath, String? profileOverride, bool debug);
  TaskEither<ProfileFailure, String> generateConfig(String id);
  TaskEither<ProfileFailure, String> getRawConfig(String id);
}

class ProfileRepositoryImpl with ExceptionHandler, InfraLogger implements ProfileRepository {
  ProfileRepositoryImpl({
    required ProfileDataSource profileDataSource,
    required ProfilePathResolver profilePathResolver,
    required HiddifyCoreService singbox,
    required ConfigOptionRepository configOptionRepository,
    required ProfileParser profileParser,
  }) : _profileParser = profileParser,
       _configOptionRepo = configOptionRepository,
       _singbox = singbox,
       _profilePathResolver = profilePathResolver,
       _profileDataSource = profileDataSource;

  final ProfileDataSource _profileDataSource;
  final ProfilePathResolver _profilePathResolver;
  final HiddifyCoreService _singbox;
  final ConfigOptionRepository _configOptionRepo;
  final ProfileParser _profileParser;

  @override
  TaskEither<ProfileFailure, Unit> init() {
    return exceptionHandler(() async {
      if (!kIsWeb) {
        if (!await _profilePathResolver.directory.exists()) {
          await _profilePathResolver.directory.create(recursive: true);
        }
      }

      return right(unit);
    }, ProfileUnexpectedFailure.new);
  }

  @override
  TaskEither<ProfileFailure, ProfileEntity?> getById(String id) {
    return TaskEither.tryCatch(
      () => _profileDataSource.getById(id).then((value) => value?.toEntity()),
      ProfileUnexpectedFailure.new,
    );
  }

  @override
  TaskEither<ProfileFailure, Unit> setAsActive(String id) {
    return TaskEither.tryCatch(() async {
      await _profileDataSource.edit(id, const ProfileEntriesCompanion(active: Value(true)));
      return unit;
    }, ProfileUnexpectedFailure.new);
  }

  @override
  TaskEither<ProfileFailure, Unit> setPinned(String id, bool pinned) {
    return TaskEither.tryCatch(() async {
      await _profileDataSource.edit(id, ProfileEntriesCompanion(pinned: Value(pinned)));
      return unit;
    }, ProfileUnexpectedFailure.new);
  }

  @override
  TaskEither<ProfileFailure, Unit> setUserOverride(String id, UserOverride userOverride) {
    return TaskEither.tryCatch(() async {
      await _profileDataSource.edit(id, ProfileEntriesCompanion(userOverride: Value(userOverride.toStr())));
      return unit;
    }, ProfileUnexpectedFailure.new);
  }

  @override
  TaskEither<ProfileFailure, Unit> deleteById(String id, bool isActive) {
    return TaskEither.tryCatch(() async {
      await _profileDataSource.deleteById(id, isActive);
      try {
        await _profilePathResolver.file(id).delete();
      } finally {
        // One at a time: a rebuild that read its sources before another deletion must not write after it.
        await (_aggregateRefresh = _aggregateRefresh.then((_) => _refreshAggregateConfigs(id)));
      }
      return unit;
    }, ProfileUnexpectedFailure.new);
  }

  /// The last refresh of the aggregate configs; it never fails.
  Future<void> _aggregateRefresh = Future.value();

  /// Deletes the configs built from all the profiles, which hold the servers of the deleted one too, and builds
  /// again the ones that were there: Android's Quick Settings tile and always-on VPN start the last used file
  /// without the app preparing it. When they can not be built they stay deleted, until the next connect in the app.
  /// The profile is already gone here, so a failure is logged, not returned.
  Future<void> _refreshAggregateConfigs(String deletedId) async {
    final built = <AggregateMode>[];
    for (final mode in AggregateMode.values) {
      try {
        await _profilePathResolver.file(mode.id).delete();
        built.add(mode);
      } on PathNotFoundException {
        // never built, or already deleted
      } on FileSystemException catch (error, stackTrace) {
        // still there with the deleted servers, so replacing it matters even more
        built.add(mode);
        loggy.warning("could not delete the aggregate config [${mode.id}]", error, stackTrace);
      }
    }
    if (built.isEmpty) return;
    try {
      final content = await _aggregateContent(deletedId);
      for (final mode in built) {
        await _writeAggregateConfig(mode, content);
      }
    } catch (error, stackTrace) {
      // only the type: a parse error quotes the config, which holds the servers' credentials
      loggy.warning("could not rebuild the aggregate configs: ${error.runtimeType}", null, stackTrace);
    }
  }

  /// The config of all the saved profiles but [deletedId]. Throws when one can not be read or no server is left.
  Future<String> _aggregateContent(String deletedId) async {
    final profiles = (await watchAll().first).getOrElse((failure) => throw failure);
    final sources = <({String id, String name, Map<String, dynamic> config})>[];
    for (final profile in profiles) {
      if (profile.id == deletedId || AggregateMode.fromId(profile.id) != null) continue;
      final content = await _profilePathResolver.file(profile.id).readAsString();
      sources.add((id: profile.id, name: profile.name, config: jsonDecode(content) as Map<String, dynamic>));
    }
    // the strategy only decides the outbound the app selects after a start, not the config
    return jsonEncode(aggregateConfig(sources, strategy: 'lowest-delay').config);
  }

  /// Replaces the config of [mode] in one step, through a temp file no connect that prepares it can be using.
  Future<void> _writeAggregateConfig(AggregateMode mode, String content) async {
    final temp = _profilePathResolver.tempFile('${mode.id}.${const Uuid().v4()}');
    try {
      await temp.writeAsString(content, flush: true);
      await temp.rename(_profilePathResolver.file(mode.id).path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  @override
  Stream<Either<ProfileFailure, ProfileEntity?>> watchActiveProfile() {
    return _profileDataSource.watchActiveProfile().map((event) => event?.toEntity()).handleExceptions((
      error,
      stackTrace,
    ) {
      loggy.error("error watching active profile", error, stackTrace);
      return ProfileUnexpectedFailure(error, stackTrace);
    });
  }

  @override
  Stream<Either<ProfileFailure, bool>> watchHasAnyProfile() {
    return _profileDataSource
        .watchProfilesCount()
        .map((event) => event != 0)
        .handleExceptions(ProfileUnexpectedFailure.new);
  }

  /// [entry] as a profile, or null when it can not be read, logged.
  ProfileEntity? _readable(ProfileEntry entry) {
    try {
      return entry.toEntity();
    } catch (error, stackTrace) {
      loggy.warning("profile [${entry.id}] (${entry.name}) can not be read, left out of the list", error, stackTrace);
      return null;
    }
  }

  @override
  Stream<Either<ProfileFailure, List<ProfileEntity>>> watchAll({
    ProfilesSort sort = ProfilesSort.lastUpdate,
    SortMode sortMode = SortMode.ascending,
  }) {
    return _profileDataSource
        .watchAll(sort: sort, sortMode: sortMode)
        // each profile on its own: one that can not be read is left out, not every profile with it
        .map((event) => [for (final entry in event) ?_readable(entry)])
        .handleExceptions(ProfileUnexpectedFailure.new);
  }

  @override
  TaskEither<ProfileFailure, Unit> upsertRemote(
    String url, {
    UserOverride? userOverride,
    CancelToken? cancelToken,
    bool activate = false,
    DownloadRetryCallback? onRetry,
  }) =>
      TaskEither.tryCatch(() async {
        final profEntity = await _profileDataSource.getByUrl(url).then((profEntry) => profEntry?.toEntity());
        // adding a profile that is already there selects it, before the update, which may fail on a server that
        // is down: the profile is there either way
        if (activate && profEntity != null && !profEntity.active) {
          await _profileDataSource.edit(profEntity.id, const ProfileEntriesCompanion(active: Value(true)));
        }
        return profEntity;
      }, ProfileFailure.unexpected).flatMap((profEntity) {
        // if profile is null, generate id
        final id = profEntity?.id ?? const Uuid().v4();
        final file = _profilePathResolver.file(id);
        final tempFile = _profilePathResolver.tempFile(id);
        final TaskEither<ProfileFailure, Unit> task;
        if (profEntity != null && profEntity is RemoteProfileEntity) {
          // Update
          if (userOverride != null) {
            profEntity = profEntity.copyWith(userOverride: userOverride);
          }
          task = _profileParser
              .updateRemote(rp: profEntity, tempFilePath: tempFile.path, cancelToken: cancelToken, onRetry: onRetry)
              .flatMap(
                (profEntity) =>
                    validateConfig(
                      file.path,
                      tempFile.path,
                      ProfileParser.profileOverrideHelper(profile: profEntity),
                      false,
                    ).flatMap(
                      (unit) => TaskEither.tryCatch(() async {
                        await _profileDataSource.edit(id, profEntity);
                        return unit;
                      }, ProfileFailure.unexpected),
                    ),
              );
        } else {
          // Add
          task = _profileParser
              .addRemote(
                id: id,
                url: url,
                tempFilePath: tempFile.path,
                userOverride: userOverride,
                cancelToken: cancelToken,
                onRetry: onRetry,
              )
              .flatMap(
                (profEntity) =>
                    validateConfig(
                      file.path,
                      tempFile.path,
                      ProfileParser.profileOverrideHelper(profile: profEntity),
                      false,
                    ).flatMap(
                      (unit) => TaskEither.tryCatch(() async {
                        await _profileDataSource.insert(profEntity);
                        return unit;
                      }, ProfileFailure.unexpected),
                    ),
              );
        }
        // The task is lazy: run it inside the try, so finally runs after it, not before.
        return TaskEither(() async {
          try {
            return await task.run();
          } finally {
            if (tempFile.existsSync()) tempFile.deleteSync();
          }
        });
      });

  @override
  TaskEither<ProfileFailure, String> addLocal(String content, {UserOverride? userOverride}) =>
      TaskEither.tryCatch(() async {
        final id = const Uuid().v4();
        final file = _profilePathResolver.file(id);
        final tempFile = _profilePathResolver.tempFile(id);
        try {
          await tempFile.writeAsString(content);
          final task = _profileParser
              .addLocal(id: id, content: content, tempFilePath: tempFile.path, userOverride: userOverride)
              .flatMap(
                (profEntity) =>
                    validateConfig(
                      file.path,
                      tempFile.path,
                      ProfileParser.profileOverrideHelper(profile: profEntity),
                      false,
                    ).flatMap(
                      (_) => TaskEither.tryCatch(() async {
                        await _profileDataSource.insert(profEntity);
                        return id;
                      }, ProfileFailure.unexpected),
                    ),
              );
          return (await task.run()).getOrElse((l) => throw l);
        } finally {
          if (tempFile.existsSync()) tempFile.deleteSync();
        }
      }, ProfileFailure.unexpected);

  @override
  TaskEither<ProfileFailure, Unit> offlineUpdate(ProfileEntity profile, String nContent) =>
      TaskEither.tryCatch(
        () async => await _profileDataSource.getById(profile.id).then((profEntry) => profEntry?.toEntity()),
        ProfileFailure.unexpected,
      ).flatMap((oProfile) {
        if (oProfile == null || oProfile.runtimeType != profile.runtimeType) throw const ProfileFailure.notFound();
        if (profile.userOverride == null) loggy.warning('Updaing profile content with "userOverride" == null');
        final id = oProfile.id;
        final file = _profilePathResolver.file(id);
        final tempFile = _profilePathResolver.tempFile(id);
        final task = TaskEither.tryCatch(() async => await tempFile.writeAsString(nContent), ProfileFailure.unexpected)
            .flatMap(
              (_) =>
                  TaskEither.fromEither(
                    _profileParser.offlineUpdate(
                      profile: oProfile.copyWith(userOverride: profile.userOverride),
                      tempFilePath: tempFile.path,
                    ),
                  ).flatMap(
                    (profEntity) =>
                        validateConfig(
                          file.path,
                          tempFile.path,
                          ProfileParser.profileOverrideHelper(profile: profEntity),
                          false,
                        ).flatMap(
                          (unit) => TaskEither.tryCatch(() async {
                            await _profileDataSource.edit(id, profEntity);
                            return unit;
                          }, ProfileFailure.unexpected),
                        ),
                  ),
            );
        // The task is lazy: run it inside the try, so finally runs after it, not before.
        return TaskEither(() async {
          try {
            return await task.run();
          } finally {
            if (tempFile.existsSync()) tempFile.deleteSync();
          }
        });
      });

  @override
  TaskEither<ProfileFailure, Unit> validateConfig(String path, String tempPath, String? profileOverride, bool debug) =>
      TaskEither.fromEither(_configOptionRepo.fullOptionsOverrided(profileOverride))
          .mapLeft((configOptionFailure) => ProfileFailure.invalidConfig(null, configOptionFailure))
          .flatMap(
            (overridedOptions) => _singbox
                .changeOptions(overridedOptions)
                .mapLeft(ProfileFailure.invalidConfig)
                .flatMap(
                  (_) => _singbox.validateConfigByPath(path, tempPath, debug).mapLeft(ProfileFailure.invalidConfig),
                ),
          );

  @override
  TaskEither<ProfileFailure, String> generateConfig(String id) => TaskEither.fromEither(
    Either.tryCatch(() => _profilePathResolver.file(id), ProfileFailure.unexpected),
  ).flatMap((configFile) => _singbox.generateFullConfigByPath(configFile.path).mapLeft(ProfileFailure.unexpected));

  @override
  TaskEither<ProfileFailure, String> getRawConfig(String id) {
    return TaskEither.fromEither(
      Either.tryCatch(() => _profilePathResolver.file(id), ProfileFailure.unexpected),
    ).flatMap((configFile) => TaskEither.tryCatch(() => configFile.readAsString(), ProfileFailure.unexpected));
  }
}
