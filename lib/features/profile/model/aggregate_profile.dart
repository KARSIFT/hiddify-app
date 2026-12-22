import 'package:hiddify/features/profile/model/profile_entity.dart';

enum AggregateMode {
  lowest,
  balance;

  String get id => 'all-subscriptions-$name';

  static AggregateMode? fromId(String id) {
    for (final mode in values) {
      if (mode.id == id) return mode;
    }
    return null;
  }

  /// Keeps every server running: keep top would otherwise leave only the fastest few of all the
  /// subscriptions to choose from or balance over.
  ProfileEntity profile(String label, DateTime revision) => ProfileEntity.local(
    id: id,
    active: true,
    name: label,
    lastUpdate: revision,
    userOverride: const UserOverride(keepTop: -1),
  );
}
