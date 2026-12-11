enum GameCallTrack {
  intro('intro', 'Úvod'),
  breathingHeartbeat('breathing_heartbeat', 'Dech a tlukot srdce');

  const GameCallTrack(this.id, this.label);

  final String id;
  final String label;

  static GameCallTrack? fromId(Object? id) {
    for (final track in values) {
      if (track.id == id) return track;
    }
    return null;
  }
}
