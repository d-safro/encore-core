import 'dart:convert';

import 'package:encore_core/data/episode_alerts.dart';
import 'package:encore_core/data/follows.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  Future<bool> worth(Map<String, Object> kept, {DateTime? now}) async {
    SharedPreferences.setMockInitialValues(kept);
    return worthNotifying(await SharedPreferences.getInstance(), now: now ?? DateTime(2026, 6));
  }

  final follows = jsonEncode([const FollowedArtist('ar-1', 'Björk').toJson()]);

  test('Android is asked to allow notifications once there is something to tell, not only for podcasts', () async {
    expect(await worth({}), isFalse); // a new install with nothing chosen yet
    expect(await worth({'podcastSeen': <String>[]}), isFalse); // a server without podcasts
    expect(await worth({'podcastSeen': ['pe-1']}), isTrue);
    expect(await worth({'podcastSeen': <String>[], 'followedArtists': follows}), isTrue);
    expect(await worth({'podcastSeen': <String>[], 'showsPrefs': '{"city":"Oslo"}'}), isTrue);
    expect(await worth({'showsPrefs': '{"city":"Oslo"}', 'concertAlerts': false}), isFalse);
    expect(await worth({}, now: DateTime(2026, 12, 2)), isTrue); // the year in review
    expect(await worth({'reviewAnnounced': 2026}, now: DateTime(2026, 12, 2)), isFalse);
  });
}
