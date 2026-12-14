import 'dart:async';
import 'dart:io' show Platform;

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:just_audio/just_audio.dart';

import 'voice_pack_catalog.dart';

enum VoiceState { playing, stopped }

class VoiceService extends ChangeNotifier {
  VoiceService({VoicePackService? packs})
      : _packs = packs ?? VoicePackService() {
    _player.playerStateStream.listen((state) {
      if (state.processingState == ProcessingState.completed) _finish();
    });
    _player.positionStream.listen(_stopAtCueBoundary);
  }

  final VoicePackService _packs;
  static const double _maxBoostDb = 4.0;
  late final AndroidLoudnessEnhancer? _enhancer =
      Platform.isAndroid ? AndroidLoudnessEnhancer() : null;
  late final AndroidLoudnessEnhancer? _beepEnhancer =
      Platform.isAndroid ? AndroidLoudnessEnhancer() : null;
  late final AudioPlayer _player = _newPlayer(_enhancer);
  late final AudioPlayer _alertBeepPlayer = _newPlayer(_beepEnhancer);

  static AudioPlayer _newPlayer(AndroidLoudnessEnhancer? enhancer) =>
      AudioPlayer(
        audioPipeline: enhancer == null
            ? null
            : AudioPipeline(androidAudioEffects: [enhancer]),
      );

  static Future<void>? _sessionReady;

  static Future<void> _configureSession() {
    return _sessionReady ??= () async {
      try {
        final session = await AudioSession.instance;
        await session.configure(const AudioSessionConfiguration(
          avAudioSessionCategory: AVAudioSessionCategory.playback,
          avAudioSessionCategoryOptions:
              AVAudioSessionCategoryOptions.duckOthers,
          avAudioSessionMode: AVAudioSessionMode.voicePrompt,
          androidAudioAttributes: AndroidAudioAttributes(
            contentType: AndroidAudioContentType.speech,
            usage: AndroidAudioUsage.assistanceNavigationGuidance,
          ),
          androidAudioFocusGainType:
              AndroidAudioFocusGainType.gainTransientMayDuck,
          androidWillPauseWhenDucked: false,
        ));
      } catch (_) {
        _sessionReady = null;
      }
    }();
  }

  Future<void> _applyGain() async {
    final targets = <(AndroidLoudnessEnhancer?, double)>[
      (_enhancer, _outVolume),
      (_beepEnhancer, _beepVolume),
    ];
    for (final t in targets) {
      final e = t.$1;
      if (e == null) continue;
      try {
        await e.setEnabled(true);
        await e.setTargetGain(_maxBoostDb * t.$2);
      } catch (_) {}
    }
  }
  bool _beepLoaded = false;
  VoiceState _state = VoiceState.stopped;
  bool _disposed = false;
  double _volume = 1.0;
  bool _muted = false;
  double get _outVolume => _muted ? 0.0 : _volume;
  // بوق هشدار جدا از گفتار قطع/وصل می‌شود (حالت «فقط هشدار»).
  bool _alertsMuted = false;
  double get _beepVolume => _alertsMuted ? 0.0 : _volume;
  double _playbackRate = 1.0;
  int _generation = 0;
  final List<_VoiceRequest> _queue = <_VoiceRequest>[];
  bool _queueRunning = false;
  final Map<String, DateTime> _lastQueuedAt = <String, DateTime>{};
  // «مستقیم بروید» حداکثر یک‌بار در این بازه، و نه بلافاصله بعد از پیام دیگر.
  static const Duration _straightRepeatWindow = Duration(minutes: 3);
  static const Duration _straightQuietAfterAnyCue = Duration(seconds: 25);
  DateTime? _lastCueFinishedAt;
  Timer? _cueStopTimer;
  Duration? _activeCueEnd;
  int _activeCueGeneration = 0;
  String? _activeDownloadedVoice;
  String? _loadedAudioPath;
  Future<void>? _activePreload;
  Completer<void>? _cueDone;

  VoiceState get state => _state;

  void setActiveDownloadedVoice(String? fileName) {
    _activeDownloadedVoice = fileName;
    if (fileName != null && fileName.isNotEmpty) {
      _activePreload = _preloadVoiceBundle(fileName);
      unawaited(_activePreload!);
    } else {
      _activePreload = null;
    }
  }

  Future<bool> playDownloadedSample(String fileName) =>
      _playShortPreviewCue(fileName);

  Future<void> playAlert() async {
    await playAlertBeep();
  }

  Future<void> playAlertBeep() async {
    try {
      await _configureSession();
      if (!_beepLoaded) {
        await _alertBeepPlayer.setAsset('assets/audio/navigation_alert_beep.wav');
        _beepLoaded = true;
      }
      await _applyGain();
      await _alertBeepPlayer.setVolume(_beepVolume);
      await _alertBeepPlayer.seek(Duration.zero);
      unawaited(_alertBeepPlayer.play());
    } catch (_) {
      _beepLoaded = false;
    }
  }

  Future<bool> playCue(String cue) => playGuidance(chain: <String>[cue]);

  Future<bool> playGuidance({String? prefix, required List<String> chain}) async {
    final selected = _activeDownloadedVoice;
    if (selected == null || selected.isEmpty || chain.isEmpty) return false;

    final isStraight = chain.first == 'continue_straight';
    final key = isStraight
        ? '$selected|${chain.first}'
        : '$selected|${prefix ?? ''}|${chain.first}';
    final now = DateTime.now();
    final last = _lastQueuedAt[key];
    final window =
        isStraight ? _straightRepeatWindow : const Duration(seconds: 7);
    if (last != null && now.difference(last) < window) {
      return false;
    }

    final busy = _state == VoiceState.playing || _queue.isNotEmpty;
    if (isStraight) {
      // «مستقیم بروید» اطلاعات کم‌اهمیت است: اگر صدای دیگری در حال پخش/صف است
      // یا تازه پخش شده، اصلاً گفته نشود.
      final sinceAny = _lastCueFinishedAt == null
          ? null
          : now.difference(_lastCueFinishedAt!);
      if (busy || (sinceAny != null && sinceAny < _straightQuietAfterAnyCue)) {
        return false;
      }
    }
    _lastQueuedAt[key] = now;
    // نسخه‌ی قدیمی‌تر همان مانور که هنوز در صف است با نسخه‌ی جدیدتر (فاصله‌ی دقیق‌تر)
    // جایگزین شود، نه این‌که هر دو پشت هم پخش شوند.
    _queue.removeWhere((r) => r.chain.first == chain.first);

    final request = _VoiceRequest(
      fileName: selected,
      prefix: prefix,
      chain: List<String>.unmodifiable(chain),
      priority: _voicePriority(chain.first),
      createdAt: now,
    );
    _queue.add(request);
    _queue.sort((a, b) => b.priority.compareTo(a.priority));
    unawaited(_drainVoiceQueue());
    return true;
  }

  int _voicePriority(String cue) {
    final c = cue.toLowerCase();
    if (c.contains('off_route') || c.contains('recalculating') ||
        c.contains('arriv')) return 100;
    if (c.contains('roundabout') || c.contains('u_turn')) return 90;
    if (c.contains('turn')) return 80;
    if (c.contains('continue') || c.contains('straight')) return 50;
    return 40;
  }

  Future<void> _drainVoiceQueue() async {
    if (_queueRunning || _disposed) return;
    _queueRunning = true;
    try {
      while (_queue.isNotEmpty && !_disposed) {
        final request = _queue.removeAt(0);
        final age = DateTime.now().difference(request.createdAt);
        if (age > const Duration(seconds: 10) && request.priority < 100) continue;

        final bundle = await _packs.playableVoiceBundle(request.fileName);
        if (bundle == null) continue;
        String? main;
        for (final cue in request.chain) {
          if (bundle.cues.containsKey(cue)) {
            main = cue;
            break;
          }
        }
        if (main == null) continue; // هیچ cueی در بسته نیست؛ بوق/کارت بصری کافی است.
        final prefix = request.prefix;
        if (prefix != null && bundle.cues.containsKey(prefix)) {
          await _playCueAndWait(request.fileName, prefix);
        }
        await _playCueAndWait(request.fileName, main);
        _lastCueFinishedAt = DateTime.now();
      }
    } finally {
      _queueRunning = false;
    }
  }

  Future<void> _playCueAndWait(String fileName, String cue) async {
    final started = await _playCueFromFile(fileName, cue);
    if (!started) return;
    final done = _cueDone;
    if (done == null) return;
    await done.future.timeout(const Duration(seconds: 15), onTimeout: () {});
  }

  Future<bool> _playShortPreviewCue(
    String fileName, {
    String? preferredCue,
  }) async {
    final bundle = await _packs.playableVoiceBundle(fileName);
    if (bundle == null || bundle.cues.isEmpty) return false;
    const candidates = <String>[
      'sample',
      'continue_straight',
      'straight',
      'turn_right',
      'turn_left',
      'speed_camera_ahead',
    ];
    final cueName =
        preferredCue != null && bundle.cues.containsKey(preferredCue)
            ? preferredCue
            : candidates.firstWhere(
                bundle.cues.containsKey,
                orElse: () => bundle.cues.keys.first,
              );
    return _playCueFromFile(
      fileName,
      cueName,
      previewLimit: const Duration(seconds: 4),
    );
  }

  Future<bool> _playCueFromFile(
    String fileName,
    String cueName, {
    Duration? previewLimit,
  }) async {
    final generation = ++_generation;
    _cueStopTimer?.cancel();
    _activeCueEnd = null;
    final previousDone = _cueDone;
    if (previousDone != null && !previousDone.isCompleted) previousDone.complete();
    _cueDone = Completer<void>();
    try {
      if (fileName == _activeDownloadedVoice) await _activePreload;
      final bundle = await _packs.playableVoiceBundle(fileName);
      final cue = bundle?.cues[cueName];
      if (bundle == null || cue == null || generation != _generation)
        return false;
      await _configureSession();
      await _player.stop();
      if (_loadedAudioPath != bundle.file.path) {
        await _player.setAudioSource(AudioSource.uri(bundle.file.uri));
        _loadedAudioPath = bundle.file.path;
      }
      if (generation != _generation) return false;
      await _applyGain();
      await _player.setVolume(_outVolume);
      await _player.setSpeed(_playbackRate);
      await _player.seek(cue.start);
      final previewEndMs = cue.start.inMilliseconds +
          (previewLimit?.inMilliseconds ??
              (cue.end - cue.start).inMilliseconds);
      final limitedEnd = Duration(
        milliseconds: previewEndMs < cue.end.inMilliseconds
            ? previewEndMs
            : cue.end.inMilliseconds,
      );
      _activeCueEnd = limitedEnd;
      _activeCueGeneration = generation;
      final playing = _player.play();
      _state = VoiceState.playing;
      _notify();
      final duration = limitedEnd - cue.start;
      final realDuration = Duration(
          milliseconds: (duration.inMilliseconds / _playbackRate).ceil());
      _cueStopTimer = Timer(
        realDuration + const Duration(milliseconds: 80),
        () => unawaited(_finishCueAtBoundary(generation)),
      );
      await playing;
      return true;
    } catch (error) {
      
      return false;
    }
  }

  void _stopAtCueBoundary(Duration position) {
    final end = _activeCueEnd;
    if (end == null || position < end || _activeCueGeneration != _generation)
      return;
    unawaited(_finishCueAtBoundary(_activeCueGeneration));
  }

  Future<void> _finishCueAtBoundary(int generation) async {
    if (generation != _generation || _activeCueEnd == null) return;
    _activeCueEnd = null;
    _cueStopTimer?.cancel();
    await _player.stop();
    _finish();
  }

  Future<void> _preloadVoiceBundle(String fileName) async {
    try {
      final bundle = await _packs.playableVoiceBundle(fileName);
      if (bundle == null || _activeDownloadedVoice != fileName) return;
      if (_loadedAudioPath != bundle.file.path) {
        await _player.setAudioSource(AudioSource.uri(bundle.file.uri));
        _loadedAudioPath = bundle.file.path;
      }
    } catch (error) {
      
    }
  }

  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    await _applyOutputVolume();
  }

  Future<void> setMuted(bool value) async {
    if (_muted == value) return;
    _muted = value;
    await _applyOutputVolume();
  }

  Future<void> _applyOutputVolume() async {
    try {
      await _player.setVolume(_outVolume);
      await _alertBeepPlayer.setVolume(_beepVolume);
    } catch (_) {}
    await _applyGain();
  }

  Future<void> setAlertsMuted(bool value) async {
    if (_alertsMuted == value) return;
    _alertsMuted = value;
    await _applyOutputVolume();
  }

  Future<void> setPlaybackRate(double rate) async {
    _playbackRate = rate.clamp(0.5, 2.0);
    await _player.setSpeed(_playbackRate);
  }

  Future<void> stop() async {
    _generation++;
    _cueStopTimer?.cancel();
    _activeCueEnd = null;
    await _player.stop();
    _finish();
  }

  void _finish() {
    _state = VoiceState.stopped;
    final done = _cueDone;
    if (done != null && !done.isCompleted) done.complete();
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _cueStopTimer?.cancel();
    _activeCueEnd = null;
    _player.dispose();
    _alertBeepPlayer.dispose();
    super.dispose();
  }
}

class _VoiceRequest {
  const _VoiceRequest({
    required this.fileName,
    required this.chain,
    required this.priority,
    required this.createdAt,
    this.prefix,
  });
  final String fileName;
  final String? prefix;
  final List<String> chain;
  final int priority;
  final DateTime createdAt;
}
