import 'dart:math';

import 'package:meta/meta.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/challenge/challenge_image.dart';

/// What passing a challenge does.
@immutable
sealed class ChallengePurpose {
  const ChallengePurpose();
}

/// Early exit of the lock of [blockId] (PLAN §3.4).
@immutable
final class ExitPurpose extends ChallengePurpose {
  const ExitPurpose(this.blockId);

  final String blockId;

  @override
  bool operator ==(Object other) =>
      other is ExitPurpose && other.blockId == blockId;

  @override
  int get hashCode => blockId.hashCode;
}

/// Activation of the fallback mode (PLAN §3.6).
@immutable
final class FallbackPurpose extends ChallengePurpose {
  const FallbackPurpose();

  @override
  bool operator ==(Object other) => other is FallbackPurpose;

  @override
  int get hashCode => (FallbackPurpose).hashCode;
}

/// One running challenge.
final class ActiveChallenge {
  ActiveChallenge(this.id, this.purpose, this.session, this.lastActivity);

  final String id;
  final ChallengePurpose purpose;
  final ChallengeSession session;
  Duration lastActivity;
}

/// The running challenges: at most one per purpose (decision 006).
final class ChallengeManager {
  ChallengeManager({
    required this._random,
    required this._clock,
    required this._renderer,
    this.rules = const TypingRules(),
  });

  final Random _random;
  final MonotonicClock _clock;
  final ChallengeImageRenderer _renderer;
  final TypingRules rules;
  final Map<String, ActiveChallenge> _byId = {};

  /// Starts a challenge of [length] characters for [purpose], replacing the
  /// previous one with the same purpose.
  ActiveChallenge start(ChallengePurpose purpose, int length) {
    removeFor(purpose);
    final id = [
      for (var i = 0; i < 16; i++)
        _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
    final challenge = ActiveChallenge(
      id,
      purpose,
      ChallengeSession(length: length, random: _random, rules: rules),
      _clock.elapsed,
    );
    _byId[id] = challenge;
    return challenge;
  }

  ActiveChallenge? find(String id) => _byId[id];

  /// The image of the current text of [challenge] (never the text).
  ChallengeImage imageOf(ActiveChallenge challenge) => ChallengeImage(
    sessionId: challenge.id,
    length: challenge.session.length,
    generation: challenge.session.generation,
    png: _renderer.renderPng(challenge.session.target),
  );

  void remove(String id) => _byId.remove(id);

  void removeFor(ChallengePurpose purpose) =>
      _byId.removeWhere((_, c) => c.purpose == purpose);

  /// Drops challenges without activity for [timeout].
  void expireIdle(Duration timeout) {
    final now = _clock.elapsed;
    _byId.removeWhere((_, c) => now - c.lastActivity > timeout);
  }

  int get count => _byId.length;
}
