import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:path_provider/path_provider.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:volume_controller/volume_controller.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../models/video_item.dart';
import '../services/library_service.dart';
import '../services/sub_translator.dart';

enum LoopMode { off, all, one }

enum AspectOption {
  fit('Fit to Screen', BoxFit.contain),
  crop('Crop', BoxFit.cover),
  original('100%', BoxFit.contain),
  stretch('Stretch', BoxFit.fill);

  const AspectOption(this.label, this.boxFit);
  final String label;
  final BoxFit boxFit;
}

class PlayerScreen extends StatefulWidget {
  const PlayerScreen({
    super.key,
    required this.queue,
    required this.initialIndex,
  });

  final List<VideoFileItem> queue;
  final int initialIndex;

  @override
  State<PlayerScreen> createState() => _PlayerScreenState();
}

class _PlayerScreenState extends State<PlayerScreen> {
  late final Player _player;
  late final VideoController _videoController;
  late final Player _previewPlayer;
  late final VideoController _previewVideoController;

  final _lib = LibraryService.instance;
  late int _currentIndex;

  bool _isPlaying = true;
  bool _isBuffering = false;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _isSeeking = false;
  DateTime _seekLockUntil = DateTime.fromMillisecondsSinceEpoch(0);
  final ValueNotifier<Duration> _posVN = ValueNotifier(Duration.zero);
  final ValueNotifier<double> _sliderVN = ValueNotifier(0.0);
  final ValueNotifier<({bool show, int ms})> _previewVN =
      ValueNotifier((show: false, ms: 0));
  bool _previewSeekInFlight = false;
  int? _queuedPreviewMs;
  String _seekPreviewVideoPath = '';
  String _previewOpenedPath = '';
  Future<void>? _previewOpeningFuture;

  bool _showControls = true;
  bool _isLocked = false;
  bool _showUnlockHint = false;
  bool _showRemainingTime = false;
  bool _isLandscape = true;
  double _speed = 1.0;
  bool _hold2xActive = false;
  double _holdSpeed = 2.0;
  double _holdStartX = 0.0;
  double _holdStartY = 0.0;
  int? _holdPointerId;
  Timer? _holdTimer;
  double _preHoldSpeed = 1.0;
  int _nightGamma = 0;
  int _decoderIdx = 0; // 0: HW Direct (mediacodec), 1: HW+ (mediacodec-copy + deband), 2: SW (no)
  int _fpsModeIdx = 0; // 0: 24fps Native (0-Lag), 1: 60Hz Smooth (GPU), 2: 60Hz Flow (GPU)
  String _eqPreset = 'off';
  double _subSize = 40.0;
  double _subDelay = 0.0;
  double _audioDelay = 0.0;
  bool _translatingSub = false;
  SubLanguageMode? _liveSubMode;
  bool _dualSubMode = false;
  String _liveSubText = '';
  String _dualSubEngText = '';
  String _lastLiveSrc = '';
  final Map<String, String> _liveSubCache = {};
  String _subColorHex = '#FFFFFFFF';
  String _subBackHex = '#AF000000';

  double _zoom = 1.0;
  double _zoomBase = 1.0;
  Offset _pan = Offset.zero;
  bool _isInPip = false;
  int _sleepSecondsLeft = 0;
  bool _sleepAfterVideo = false;
  Timer? _sleepTimer;

  LoopMode _loopMode = LoopMode.off;
  AspectOption _aspect = AspectOption.fit;
  bool _shuffleEnabled = false;
  bool _voiceBoosterOn = false;
  bool _amoledEyeCareOn = false;
  int? _abStartMs;
  int? _abEndMs;

  double _brightness = 0.5;
  double _volume = 0.7;

  String? _osdText;
  IconData? _osdIcon;
  double? _osdMeterValue; // 0..1 when showing vertical brightness/volume meter

  // Gesture tracking
  String? _dragMode; // 'bright', 'vol', 'seek'
  double _dragStartVal = 0.0;
  Duration _seekPreviewPos = Duration.zero;

  Timer? _hideTimer;
  Timer? _osdTimer;
  Timer? _saveTimer;
  Timer? _unlockHintTimer;

  final List<StreamSubscription> _subs = [];
  bool _completedLock = false;

  VideoFileItem get _currentItem => widget.queue[_currentIndex];

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex.clamp(0, widget.queue.length - 1);
    _nightGamma = _lib.nightGamma;
    _eqPreset = _lib.eqPreset;
    _subSize = _lib.subSize;
    _subColorHex = _lib.subColor;
    _subBackHex = _lib.subBack;

    _lib.setPipListener((inPip) {
      if (mounted) {
        setState(() {
          _isInPip = inPip;
          if (inPip) _showControls = false;
        });
      }
    });

    _player = Player();
    _videoController = VideoController(
      _player,
      configuration: const VideoControllerConfiguration(
        enableHardwareAcceleration: true,
        hwdec: 'mediacodec',
      ),
    );
    _videoController.platform.future.then((_) {
      if (mounted) _applyMpvProps();
    });

    _previewPlayer = Player();
    _previewVideoController = VideoController(
      _previewPlayer,
      configuration: const VideoControllerConfiguration(
        enableHardwareAcceleration: false,
        hwdec: 'no',
      ),
    );
    _previewVideoController.platform.future.then((_) {
      if (mounted) _configurePreviewPlayer();
    });

    _enterFullscreenLandscape();
    _initSystemControls();
    _bindStreams();
    _openCurrent(isFirst: true);

    _saveTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      _saveCurrentPosition();
    });
  }

  Future<void> _enterFullscreenLandscape() async {
    await WakelockPlus.enable();
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  Future<void> _toggleOrientation() async {
    setState(() => _isLandscape = !_isLandscape);
    if (_isLandscape) {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
    _resetHideTimer();
  }

  Future<void> _initSystemControls() async {
    try {
      VolumeController.instance.showSystemUI = false;
      final v = await VolumeController.instance.getVolume();
      if (mounted) setState(() => _volume = v.clamp(0.0, 1.0));
    } catch (_) {}
    try {
      final b = await ScreenBrightness.instance.system;
      if (mounted) setState(() => _brightness = b.clamp(0.0, 1.0));
    } catch (_) {}
  }

  void _bindStreams() {
    _subs.add(_player.stream.playing.listen((v) {
      if (mounted) setState(() => _isPlaying = v);
    }));
    _subs.add(_player.stream.buffering.listen((v) {
      if (mounted) setState(() => _isBuffering = v);
    }));
    _subs.add(_player.stream.position.listen((p) {
      if (!mounted || _isSeeking || DateTime.now().isBefore(_seekLockUntil)) return;
      _position = p;
      _posVN.value = p;
      if (_abStartMs != null && _abEndMs != null && p.inMilliseconds >= _abEndMs!) {
        _player.seek(Duration(milliseconds: _abStartMs!));
      }
    }));
    _subs.add(_player.stream.duration.listen((d) {
      if (mounted) setState(() => _duration = d);
    }));
    _subs.add(_player.stream.completed.listen((done) {
      if (done && !_completedLock) {
        _completedLock = true;
        _handlePlaybackCompleted();
      }
    }));
    _subs.add(_player.stream.subtitle.listen((lines) {
      if (!mounted || _liveSubMode == null) return;
      _onLiveSubtitleCue(lines);
    }));
  }

  Future<void> _onLiveSubtitleCue(List<String> lines) async {
    final mode = _liveSubMode;
    if (mode == null) return;
    final src = lines.map((e) => e.trim()).where((e) => e.isNotEmpty).join(' ');
    if (src.isEmpty) {
      _lastLiveSrc = '';
      if (_liveSubText.isNotEmpty && mounted) {
        setState(() {
          _liveSubText = '';
          _dualSubEngText = '';
        });
      }
      return;
    }
    if (src == _lastLiveSrc) return;
    _lastLiveSrc = src;

    final key = '${mode.name}:$src';
    final cached = _liveSubCache[key];
    if (cached != null) {
      if (mounted) {
        setState(() {
          _liveSubText = cached;
          _dualSubEngText = src;
        });
      }
      return;
    }

    final (res, _) = await SubTranslator.translateLines([src], mode: mode);
    final out = res.isNotEmpty ? res.first : src;
    if (_liveSubCache.length > 500) {
      _liveSubCache.clear();
    }
    _liveSubCache[key] = out;
    if (mounted && _lastLiveSrc == src && _liveSubMode == mode) {
      setState(() {
        _liveSubText = out;
        _dualSubEngText = src;
      });
    }
  }

  String get _decoderLabel {
    switch (_decoderIdx) {
      case 0:
        return 'HW';
      case 1:
        return 'HW+';
      default:
        return 'SW';
    }
  }

  String get _fpsModeLabel {
    switch (_fpsModeIdx) {
      case 1:
        return '60Hz Smooth';
      case 2:
        return '60Hz Flow';
      default:
        return '24fps';
    }
  }

  Future<void> _applyMpvProps() async {
    try {
      final native = _player.platform as dynamic;
      final isHiRes = _currentItem.height >= 1000 || _currentItem.width >= 1900;
      // Avoid mediacodec-copy readback crash/stutter on 1080p+/4K HEVC: use zero-copy mediacodec or SW.
      final hw = _decoderIdx == 0
          ? 'mediacodec'
          : (_decoderIdx == 1 ? (isHiRes ? 'mediacodec' : 'mediacodec-copy') : 'no');
      await native.setProperty('hwdec', hw);
      await native.setProperty('ao', 'aaudio,audiotrack,opensles');
      await native.setProperty('hr-seek', 'no');
      await native.setProperty('hr-seek-framedrop', 'yes');
      await native.setProperty('demuxer-seekable-cache', 'yes');
      await native.setProperty('cache', 'yes');
      await native.setProperty('demuxer-max-bytes', '64MiB');
      await native.setProperty('demuxer-readahead-secs', '15');
      await native.setProperty('framedrop', 'vo');
      await native.setProperty('autosync', '0');
      await native.setProperty('audio-buffer', '0.05');
      await native.setProperty('audio-wait-open', '0');
      await native.setProperty('audio-stream-silence', 'yes');
      await native.setProperty('initial-audio-sync', 'yes');
      await native.setProperty('video-latency-hacks', 'yes');
      await native.setProperty('audio-pitch-correction', 'yes');
      await native.setProperty('audio-channels', 'stereo');
      await native.setProperty('audio-normalize-downmix', 'yes');
      await native.setProperty('audio-delay', _audioDelay.toStringAsFixed(2));
      await native.setProperty('vd-lavc-threads', '4');
      await native.setProperty('scale', 'catmull_rom');
      await native.setProperty('cscale', 'catmull_rom');
      await native.setProperty('dscale', 'mitchell');
      await native.setProperty('correct-downscaling', 'yes');
      await native.setProperty('sigmoid-upscaling', 'no');
      await native.setProperty('tone-mapping', 'bt.2390');
      await native.setProperty('dither-depth', 'auto');
      await native.setProperty('sharpen', '0.15');
      await native.setProperty('contrast', '3');
      await native.setProperty('saturation', '6');
      await native.setProperty('deband', (_decoderIdx == 1 && !isHiRes) ? 'yes' : 'no');
      await native.setProperty('volume-max', '200');
      if (_fpsModeIdx == 0) {
        await native.setProperty('interpolation', 'no');
        await native.setProperty('override-display-fps', '0');
        await native.setProperty('video-sync', 'audio');
      } else {
        await native.setProperty('override-display-fps', '60');
        await native.setProperty('video-sync', 'display-resample');
        await native.setProperty('interpolation', 'yes');
        await native.setProperty('tscale', (_fpsModeIdx == 2 && !isHiRes) ? 'mitchell' : 'oversample');
      }
      await native.setProperty('gamma', '$_nightGamma');
      await native.setProperty('sub-font-size', '${_subSize.round()}');
      await native.setProperty('sub-delay', '${_subDelay.toStringAsFixed(2)}');
      await native.setProperty('sub-color', _subColorHex);
      await native.setProperty('sub-back-color', _subBackHex);
      await native.setProperty('af', _eqFilterFor(_eqPreset));
    } catch (_) {}
  }

  static const _eqNames = {
    'off': 'Normal (Flat)',
    'voice': 'Clear Voice',
    'voice_lock': 'Voice Lock (Night Pro)',
    'bass': 'Bass Boost',
    'cinema': 'Cinema Surround',
    'night': 'Night Loudness',
  };

  String _eqFilterFor(String key) {
    switch (key) {
      case 'voice':
        return 'lavfi=[equalizer=f=300:t=q:w=1:g=-3,equalizer=f=2200:t=q:w=1.2:g=6,equalizer=f=4500:t=q:w=1.2:g=3]';
      case 'voice_lock':
        return 'lavfi=[acompressor=threshold=-22dB:ratio=6:attack=5:release=150:makeup=5dB,equalizer=f=250:t=q:w=1:g=-3,equalizer=f=2200:t=q:w=1.2:g=6,equalizer=f=4500:t=q:w=1.2:g=3]';
      case 'bass':
        return 'lavfi=[equalizer=f=70:t=q:w=1.2:g=7,equalizer=f=140:t=q:w=1.2:g=4]';
      case 'cinema':
        return 'lavfi=[equalizer=f=80:t=q:w=1.2:g=4,equalizer=f=2500:t=q:w=1.2:g=4,equalizer=f=8000:t=q:w=1.2:g=4]';
      case 'night':
        return 'lavfi=[acompressor=threshold=-20dB:ratio=4:makeup=4dB]';
      default:
        return '';
    }
  }

  Future<void> _cycleFpsMode() async {
    setState(() => _fpsModeIdx = (_fpsModeIdx + 1) % 3);
    await _applyMpvProps();
    final desc = _fpsModeIdx == 0
        ? '24fps Native (Zero Lag)'
        : (_fpsModeIdx == 1 ? '60Hz Smooth (GPU)' : '60Hz Flow (GPU)');
    _flashOsd('FPS: $desc', Icons.motion_photos_on_rounded);
  }

  Future<void> _cycleDecoder() async {
    setState(() => _decoderIdx = (_decoderIdx + 1) % 3);
    await _applyMpvProps();
    final desc = _decoderIdx == 0
        ? 'HW Direct (Zero Lag)'
        : (_decoderIdx == 1 ? 'HW+ Deband' : 'SW Decoder');
    _flashOsd('Decoder: $desc', Icons.memory_rounded);
  }

  Future<void> _openCurrent({bool isFirst = false}) async {
    _completedLock = false;
    _liveSubText = '';
    _lastLiveSrc = '';
    _previewSeekInFlight = false;
    _queuedPreviewMs = null;
    _previewOpenedPath = '';
    _previewOpeningFuture = null;
    _previewVN.value = (show: false, ms: 0);
    _seekPreviewVideoPath = _currentItem.path;
    final item = _currentItem;
    Future.delayed(const Duration(milliseconds: 350), () {
      if (mounted && _seekPreviewVideoPath == item.path) {
        _ensurePreviewOpen(item.path);
      }
    });
    final positions = _lib.getPositions();
    final savedMs = positions[item.path] ?? 0;

    await _applyMpvProps();
    await _player.open(Media(item.path), play: true);
    await _player.setRate(_speed);

    // Auto-load cached Hinglish subtitle if already converted previously
    try {
      final tempDir = await getTemporaryDirectory();
      final base = item.name.replaceAll(RegExp(r'\.[^.]+$'), '');
      final c1 = File('${File(item.path).parent.path}/$base.hinglish.srt');
      final c2 = File('${tempDir.path}/$base.hinglish.srt');
      final cached = c1.existsSync() ? c1 : (c2.existsSync() ? c2 : null);
      if (cached != null) {
        await _player.setSubtitleTrack(SubtitleTrack.uri(cached.path));
      }
    } catch (_) {}

    if (savedMs > 8000) {
      Future.delayed(const Duration(milliseconds: 550), () async {
        if (!mounted) return;
        final durMs = _duration.inMilliseconds;
        if (durMs == 0 || savedMs < durMs - 20000) {
          await _player.seek(Duration(milliseconds: savedMs));
          _flashOsd('Resumed ${formatDurationMs(savedMs)}', Icons.play_arrow_rounded);
        }
      });
    } else if (!isFirst) {
      _flashOsd('Playing: ${item.displayName}', Icons.skip_next_rounded);
    }
    _resetHideTimer();
  }

  Future<void> _saveCurrentPosition() async {
    final posMs = _position.inMilliseconds;
    final durMs = _duration.inMilliseconds;
    if (posMs > 0) {
      await _lib.savePosition(_currentItem.path, posMs, durMs);
    }
  }

  Future<void> _handlePlaybackCompleted() async {
    if (_sleepAfterVideo) {
      _sleepAfterVideo = false;
      await _player.pause();
      await _lib.clearPosition(_currentItem.path);
      _flashOsd('Sleep: Stopped after video', Icons.timer_off_rounded);
      return;
    }
    if (_loopMode == LoopMode.one) {
      _completedLock = false;
      await _player.seek(Duration.zero);
      await _player.play();
      return;
    }
    await _lib.clearPosition(_currentItem.path);
    if (_currentIndex + 1 < widget.queue.length || _loopMode == LoopMode.all) {
      await _playNext(auto: true);
    } else {
      _flashOsd('Playback Finished', Icons.check_circle_outline);
    }
  }

  bool get _hasNext => _currentIndex + 1 < widget.queue.length || _loopMode == LoopMode.all;
  bool get _hasPrev => _currentIndex > 0 || _loopMode == LoopMode.all;

  Future<void> _playNext({bool auto = false}) async {
    if (!_hasNext) {
      _flashOsd('Last video in folder', Icons.info_outline);
      return;
    }
    await _saveCurrentPosition();
    setState(() {
      if (_shuffleEnabled && widget.queue.length > 1) {
        final rng = math.Random();
        var pick = _currentIndex;
        while (pick == _currentIndex) {
          pick = rng.nextInt(widget.queue.length);
        }
        _currentIndex = pick;
      } else {
        _currentIndex = (_currentIndex + 1) % widget.queue.length;
      }
      _abStartMs = null;
      _abEndMs = null;
    });
    await _openCurrent();
  }

  Future<void> _playPrev() async {
    if (!_hasPrev) {
      _flashOsd('First video in folder', Icons.info_outline);
      return;
    }
    await _saveCurrentPosition();
    setState(() {
      _currentIndex = (_currentIndex - 1 + widget.queue.length) % widget.queue.length;
    });
    await _openCurrent();
  }

  Future<void> _seekBy(int seconds) async {
    final targetMs = (_position.inMilliseconds + seconds * 1000)
        .clamp(0, math.max(0, _duration.inMilliseconds))
        .toInt();
    await _player.seek(Duration(milliseconds: targetMs));
    _flashOsd(
      seconds > 0 ? '+${seconds}s' : '${seconds}s',
      seconds > 0 ? Icons.fast_forward_rounded : Icons.fast_rewind_rounded,
    );
    _resetHideTimer();
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    if (!_showControls) {
      setState(() => _showControls = true);
    }
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _isPlaying && !_isSeeking) {
        setState(() => _showControls = false);
      }
    });
  }

  void _flashOsd(String text, IconData icon, {double? meter}) {
    _osdTimer?.cancel();
    setState(() {
      _osdText = text;
      _osdIcon = icon;
      _osdMeterValue = meter;
    });
    _osdTimer = Timer(const Duration(milliseconds: 1100), () {
      if (mounted) {
        setState(() {
          _osdText = null;
          _osdIcon = null;
          _osdMeterValue = null;
        });
      }
    });
  }

  void _toggleLock() {
    setState(() {
      _isLocked = !_isLocked;
      _showControls = !_isLocked;
      _showUnlockHint = _isLocked;
    });
    if (_isLocked) {
      _unlockHintTimer?.cancel();
      _unlockHintTimer = Timer(const Duration(seconds: 3), () {
        if (mounted) setState(() => _showUnlockHint = false);
      });
    } else {
      _resetHideTimer();
    }
  }

  void _onLockedTap() {
    setState(() => _showUnlockHint = !_showUnlockHint);
    if (_showUnlockHint) {
      _unlockHintTimer?.cancel();
      _unlockHintTimer = Timer(const Duration(seconds: 3), () {
        if (mounted) setState(() => _showUnlockHint = false);
      });
    }
  }

  void _onScaleStart(ScaleStartDetails d, double width) {
    if (_isLocked) return;
    _zoomBase = _zoom;
    _dragMode = null;
    if (d.pointerCount == 1) {
      _dragStartVal = _position.inMilliseconds.toDouble();
      _seekPreviewPos = _position;
    }
  }

  void _onScaleUpdate(ScaleUpdateDetails d, Size size) {
    if (_isLocked || _hold2xActive) return;
    if (d.pointerCount >= 2 || _dragMode == 'pinch') {
      _dragMode = 'pinch';
      setState(() {
        _zoom = (_zoomBase * d.scale).clamp(1.0, 3.0);
        if (_zoom <= 1.02) {
          _zoom = 1.0;
          _pan = Offset.zero;
        } else {
          _pan += d.focalPointDelta;
          final maxDx = size.width * (_zoom - 1.0) * 0.5;
          final maxDy = size.height * (_zoom - 1.0) * 0.5;
          _pan = Offset(_pan.dx.clamp(-maxDx, maxDx), _pan.dy.clamp(-maxDy, maxDy));
        }
      });
      _flashOsd('Zoom: ${_zoom.toStringAsFixed(1)}x', Icons.zoom_in_rounded);
      return;
    }

    final delta = d.focalPointDelta;
    if (_dragMode == null) {
      if (delta.distance < 3.0) return;
      if (_zoom > 1.05) {
        _dragMode = 'pan';
      } else if (delta.dy.abs() > delta.dx.abs()) {
        _dragMode = d.localFocalPoint.dx < size.width * 0.5 ? 'bright' : 'vol';
      } else {
        _dragMode = 'seek';
        _dragStartVal = _position.inMilliseconds.toDouble();
        _seekPreviewPos = _position;
      }
    }

    if (_dragMode == 'pan') {
      setState(() {
        _pan += delta;
        final maxDx = size.width * (_zoom - 1.0) * 0.5;
        final maxDy = size.height * (_zoom - 1.0) * 0.5;
        _pan = Offset(_pan.dx.clamp(-maxDx, maxDx), _pan.dy.clamp(-maxDy, maxDy));
      });
    } else if (_dragMode == 'bright') {
      final step = -(delta.dy) / (size.height * 0.65);
      _brightness = (_brightness + step).clamp(0.01, 1.0);
      ScreenBrightness.instance.setApplicationScreenBrightness(_brightness);
      _flashOsd(
        'Brightness ${(_brightness * 100).round()}%',
        Icons.brightness_6_rounded,
        meter: _brightness,
      );
    } else if (_dragMode == 'vol') {
      final step = -(delta.dy) / (size.height * 0.65);
      _volume = (_volume + step * 1.6).clamp(0.0, 2.0);
      if (_volume <= 1.0) {
        VolumeController.instance.setVolume(_volume);
        _player.setVolume(100.0);
      } else {
        VolumeController.instance.setVolume(1.0);
        _player.setVolume((_volume * 100.0).clamp(100.0, 200.0));
      }
      final pct = (_volume * 100).round();
      _flashOsd(
        pct > 100 ? 'Volume $pct% (Boost)' : 'Volume $pct%',
        _volume < 0.02 ? Icons.volume_off_rounded : Icons.volume_up_rounded,
        meter: (_volume / 2.0).clamp(0.0, 1.0),
      );
    } else if (_dragMode == 'seek' && _duration.inMilliseconds > 0) {
      final deltaMs = (delta.dx / size.width) * 180000.0;
      _dragStartVal = (_dragStartVal + deltaMs).clamp(0.0, _duration.inMilliseconds.toDouble());
      final nextPos = Duration(milliseconds: _dragStartVal.round());
      final prevSec = (_seekPreviewPos - _position).inSeconds;
      _seekPreviewPos = nextPos;
      _posVN.value = nextPos;
      _sliderVN.value = (_dragStartVal / _duration.inMilliseconds).clamp(0.0, 1.0);
      _requestSeekPreview(nextPos.inMilliseconds);
      final diffSec = (nextPos - _position).inSeconds;
      if (diffSec != prevSec) {
        final sign = diffSec >= 0 ? '+' : '';
        _flashOsd(
          '${formatDurationMs(nextPos.inMilliseconds)}  ($sign${diffSec}s)',
          diffSec >= 0 ? Icons.fast_forward_rounded : Icons.fast_rewind_rounded,
        );
      }
    }
  }

  Future<void> _configurePreviewPlayer() async {
    try {
      final native = _previewPlayer.platform as dynamic;
      await native.setProperty('hwdec', 'no');
      await native.setProperty('aid', 'no');
      await native.setProperty('sid', 'no');
      await native.setProperty('hr-seek', 'no');
      await native.setProperty('hr-seek-framedrop', 'yes');
      await native.setProperty('vd-lavc-threads', '4');
      await native.setProperty('vd-lavc-fast', 'yes');
      await native.setProperty('vd-lavc-skiploopfilter', 'all');
      await native.setProperty('scale', 'bilinear');
      await native.setProperty('cscale', 'bilinear');
      await native.setProperty('dither', 'no');
      await native.setProperty('audio-display', 'no');
      await native.setProperty('demuxer-max-bytes', '4MiB');
      await native.setProperty('demuxer-max-back-bytes', '1MiB');
      await native.setProperty('keep-open', 'always');
    } catch (_) {}
  }

  Future<void> _ensurePreviewOpen(String path) async {
    if (!mounted || _previewOpenedPath == path) return;
    if (_previewOpeningFuture != null) {
      await _previewOpeningFuture;
      if (_previewOpenedPath == path) return;
    }
    final fut = () async {
      await _previewVideoController.platform.future;
      await _configurePreviewPlayer();
      if (!mounted || _seekPreviewVideoPath != path) return;
      await _previewPlayer.open(Media(path), play: false);
      if (mounted && _seekPreviewVideoPath == path) {
        _previewOpenedPath = path;
      }
    }();
    _previewOpeningFuture = fut;
    try {
      await fut;
    } finally {
      if (identical(_previewOpeningFuture, fut)) {
        _previewOpeningFuture = null;
      }
    }
  }

  void _requestSeekPreview(int targetMs) {
    _previewVN.value = (show: true, ms: targetMs);
    if (_previewSeekInFlight) {
      _queuedPreviewMs = targetMs;
      return;
    }
    _pumpPreviewSeek(_currentItem.path, targetMs);
  }

  Future<void> _pumpPreviewSeek(String path, int initialMs) async {
    _previewSeekInFlight = true;
    int? nextMs = initialMs;
    try {
      if (_previewOpenedPath != path) {
        await _ensurePreviewOpen(path);
      }
      while (nextMs != null &&
          mounted &&
          _seekPreviewVideoPath == path &&
          _previewVN.value.show) {
        final targetMs = nextMs;
        _queuedPreviewMs = null;
        await _previewPlayer.seek(Duration(milliseconds: targetMs));
        if (!mounted || _seekPreviewVideoPath != path) break;
        nextMs = _queuedPreviewMs;
      }
    } catch (_) {
    } finally {
      _previewSeekInFlight = false;
    }
  }

  void _hideSeekPreview() {
    _queuedPreviewMs = null;
    if (_previewVN.value.show && mounted) {
      _previewVN.value = (show: false, ms: 0);
    }
  }

  Future<void> _setSpeedInstant(double rate) async {
    try {
      final native = _player.platform as dynamic;
      await native.setProperty('speed', rate.toStringAsFixed(2));
    } catch (_) {
      await _player.setRate(rate);
    }
  }

  void _cancelHoldSpeed() {
    _holdTimer?.cancel();
    _holdTimer = null;
    _holdPointerId = null;
    if (_hold2xActive) {
      setState(() {
        _hold2xActive = false;
        _holdSpeed = 2.0;
      });
      _setSpeedInstant(_preHoldSpeed);
    }
  }

  Future<void> _fastSeek(Duration target) async {
    try {
      final native = _player.platform as dynamic;
      final sec = (target.inMilliseconds / 1000.0).clamp(0.0, 86400.0);
      await native.command(['seek', sec.toStringAsFixed(3), 'absolute+keyframes']);
    } catch (_) {
      await _player.seek(target);
    }
  }

  Future<void> _onDragEnd() async {
    if (_hold2xActive) return;
    if (_dragMode == 'seek' && !_isLocked) {
      _seekLockUntil = DateTime.now().add(const Duration(milliseconds: 900));
      _position = _seekPreviewPos;
      _posVN.value = _seekPreviewPos;
      await _fastSeek(_seekPreviewPos);
    }
    _hideSeekPreview();
    _dragMode = null;
  }

  int _currentIntroSeconds() {
    final item = _currentItem;
    final durMs = _duration.inMilliseconds > 0 ? _duration.inMilliseconds : item.durationMs;
    return _lib.getIntroSeconds(item.path, item.folder, durMs);
  }

  void _showIntroSheet() {
    final item = _currentItem;
    final cur = _currentIntroSeconds();
    final nowSec = _position.inSeconds;
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF101726),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (_) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(14),
          children: [
            const Text('Intro Skip Time (Per Movie / Series)', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            if (nowSec >= 10 && nowSec <= 600) ...[
              ListTile(
                leading: const Icon(Icons.bookmark_add_rounded, color: Color(0xFF00D4FF)),
                title: Text('Mark Current (${formatDurationMs(nowSec * 1000)}) for Series Folder', style: const TextStyle(color: Color(0xFF38F2FF), fontWeight: FontWeight.bold)),
                onTap: () async {
                  Navigator.pop(context);
                  await _lib.setIntroSeconds(item.folder, nowSec);
                  if (mounted) setState(() {});
                  _flashOsd('Folder Intro: +${nowSec}s', Icons.bookmark_added_rounded);
                },
              ),
              ListTile(
                leading: const Icon(Icons.movie_edit, color: Colors.white70),
                title: Text('Mark Current (${formatDurationMs(nowSec * 1000)}) for This Movie Only', style: const TextStyle(color: Colors.white)),
                onTap: () async {
                  Navigator.pop(context);
                  await _lib.setIntroSeconds(item.path, nowSec);
                  if (mounted) setState(() {});
                  _flashOsd('Movie Intro: +${nowSec}s', Icons.bookmark_added_rounded);
                },
              ),
              const Divider(color: Colors.white12),
            ],
            for (final sec in [30, 45, 60, 75, 90, 120, 150])
              ListTile(
                leading: Icon(cur == sec ? Icons.check_circle : Icons.fast_forward_rounded, color: cur == sec ? const Color(0xFF00D4FF) : Colors.white54),
                title: Text('+${sec}s (Save for Folder)', style: TextStyle(color: cur == sec ? const Color(0xFF38F2FF) : Colors.white)),
                onTap: () async {
                  Navigator.pop(context);
                  await _lib.setIntroSeconds(item.folder, sec);
                  if (mounted) setState(() {});
                  _flashOsd('Folder Intro: +${sec}s', Icons.fast_forward_rounded);
                },
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _captureScreenshot() async {
    try {
      final bytes = await _player.screenshot(format: 'image/jpeg');
      if (bytes == null || bytes.isEmpty) {
        _flashOsd('Screenshot unavailable', Icons.error_outline);
        return;
      }
      final name = 'CineFlow_${DateTime.now().millisecondsSinceEpoch}.jpg';
      final ok = await _lib.saveScreenshot(bytes, name);
      _flashOsd(
        ok ? 'Saved to Pictures/CineFlow' : 'Could not save screenshot',
        ok ? Icons.camera_alt_rounded : Icons.error_outline,
      );
    } catch (_) {
      _flashOsd('Screenshot failed', Icons.error_outline);
    }
  }

  void _showEqSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF101726),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (_) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(14),
          children: [
            const Text('Audio Equalizer', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            ..._eqNames.entries.map((e) {
              final sel = _eqPreset == e.key;
              return ListTile(
                leading: Icon(
                  sel ? Icons.equalizer_rounded : Icons.graphic_eq_rounded,
                  color: sel ? const Color(0xFF00D4FF) : Colors.white54,
                ),
                title: Text(e.value, style: TextStyle(color: sel ? const Color(0xFF38F2FF) : Colors.white)),
                onTap: () async {
                  Navigator.pop(context);
                  setState(() => _eqPreset = e.key);
                  await _lib.setEqPreset(e.key);
                  await _applyMpvProps();
                  _flashOsd('EQ: ${e.value}', Icons.equalizer_rounded);
                },
              );
            }),
          ],
        ),
      ),
    );
  }

  void _setSleepTimer(int minutes, {bool afterVideo = false}) {
    _sleepTimer?.cancel();
    setState(() {
      _sleepAfterVideo = afterVideo;
      _sleepSecondsLeft = minutes * 60;
    });
    if (afterVideo) {
      _flashOsd('Sleep: After This Video', Icons.timer_rounded);
      return;
    }
    if (minutes <= 0) {
      _flashOsd('Sleep Timer Off', Icons.timer_off_rounded);
      return;
    }
    _flashOsd('Sleep Timer: ${minutes}m', Icons.timer_rounded);
    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (t) async {
      if (!mounted) {
        t.cancel();
        return;
      }
      if (_sleepSecondsLeft <= 1) {
        t.cancel();
        setState(() => _sleepSecondsLeft = 0);
        await _player.pause();
        await _saveCurrentPosition();
        _flashOsd('Sleep Timer: Paused', Icons.bedtime_rounded);
      } else {
        setState(() => _sleepSecondsLeft--);
      }
    });
  }

  void _showSleepSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF101726),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (_) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(14),
          children: [
            const Text('Sleep Timer', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            for (final mins in [0, 15, 30, 45, 60])
              ListTile(
                leading: const Icon(Icons.timer_outlined, color: Color(0xFF00D4FF)),
                title: Text(mins == 0 ? 'Off' : '$mins Minutes', style: const TextStyle(color: Colors.white)),
                onTap: () {
                  Navigator.pop(context);
                  _setSleepTimer(mins);
                },
              ),
            ListTile(
              leading: const Icon(Icons.movie_outlined, color: Color(0xFF38F2FF)),
              title: const Text('After This Video Ends', style: TextStyle(color: Colors.white)),
              onTap: () {
                Navigator.pop(context);
                _setSleepTimer(0, afterVideo: true);
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _adjustAudioDelay(double delta) async {
    _audioDelay = ((_audioDelay + delta) * 10).round() / 10.0;
    try {
      final native = _player.platform as dynamic;
      await native.setProperty('audio-delay', _audioDelay.toStringAsFixed(2));
    } catch (_) {}
    _flashOsd('Audio Sync: ${_audioDelay >= 0 ? "+" : ""}${_audioDelay.toStringAsFixed(1)}s', Icons.sync_rounded);
  }

  void _showAudioSheet() {
    final tracks = _player.state.tracks.audio;
    final active = _player.state.track.audio;
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF101726),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(14),
            children: [
              const Text(
                'Audio Tracks & Lip-Sync',
                style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              ...tracks.where((t) => t.id != 'auto' && t.id != 'no').map((t) {
                final selected = t.id == active.id;
                final title = [
                  if ((t.language ?? '').isNotEmpty) t.language!.toUpperCase(),
                  if ((t.title ?? '').isNotEmpty) t.title!,
                  if ((t.codec ?? '').isNotEmpty) t.codec!,
                ].join(' • ');
                return ListTile(
                  leading: Icon(
                    selected ? Icons.radio_button_checked : Icons.radio_button_off,
                    color: selected ? const Color(0xFF00D4FF) : Colors.white54,
                  ),
                  title: Text(
                    title.isEmpty ? 'Track #${t.id}' : title,
                    style: TextStyle(color: selected ? const Color(0xFF38F2FF) : Colors.white),
                  ),
                  onTap: () async {
                    await _player.setAudioTrack(t);
                    if (mounted) Navigator.pop(context);
                  },
                );
              }),
              const Divider(color: Colors.white12, height: 18),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                secondary: Icon(
                  Icons.record_voice_over_rounded,
                  color: _voiceBoosterOn ? const Color(0xFF34D399) : Colors.white54,
                ),
                title: const Text('Voice Booster (Loud Dialogue)', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                subtitle: const Text('Low background, clear actor voice', style: TextStyle(color: Colors.white54, fontSize: 12)),
                value: _voiceBoosterOn,
                activeThumbColor: const Color(0xFF34D399),
                onChanged: (on) async {
                  setSheet(() => _voiceBoosterOn = on);
                  setState(() => _voiceBoosterOn = on);
                  try {
                    final native = _player.platform as dynamic;
                    if (on) {
                      await native.setProperty(
                        'af',
                        'lavfi=[highpass=f=220,lowpass=f=3600,acompressor=threshold=-20dB:ratio=4:attack=5:release=60,volume=2.0]',
                      );
                      _flashOsd('Voice Booster: ON', Icons.record_voice_over_rounded);
                    } else {
                      await native.setProperty('af', _eqFilterFor(_eqPreset));
                      _flashOsd('Voice Booster: OFF', Icons.record_voice_over_rounded);
                    }
                  } catch (_) {}
                },
              ),
              const Divider(color: Colors.white12, height: 18),
              Row(
                children: [
                  const Icon(Icons.sync_rounded, color: Color(0xFF38BDF8), size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Audio Sync: ${_audioDelay >= 0 ? "+" : ""}${_audioDelay.toStringAsFixed(1)}s',
                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                    ),
                  ),
                  TextButton(
                    onPressed: () async {
                      await _adjustAudioDelay(-0.1);
                      setSheet(() {});
                    },
                    child: const Text('-0.1s', style: TextStyle(color: Color(0xFF38BDF8))),
                  ),
                  TextButton(
                    onPressed: () async {
                      _audioDelay = 0.0;
                      await _adjustAudioDelay(0.0);
                      setSheet(() {});
                    },
                    child: const Text('Reset', style: TextStyle(color: Colors.white70)),
                  ),
                  TextButton(
                    onPressed: () async {
                      await _adjustAudioDelay(0.1);
                      setSheet(() {});
                    },
                    child: const Text('+0.1s', style: TextStyle(color: Color(0xFF38BDF8))),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _setLiveSubMode(SubLanguageMode? mode) async {
    setState(() {
      _liveSubMode = mode;
      _liveSubText = '';
      _lastLiveSrc = '';
    });
    if (mode == null) {
      _flashOsd('Live Translate: Off', Icons.subtitles_off_rounded);
      return;
    }
    final active = _player.state.track.subtitle;
    if (active.id == 'no' || active.id == 'auto') {
      final avail = _player.state.tracks.subtitle
          .where((t) => t.id != 'no' && t.id != 'auto')
          .toList();
      if (avail.isNotEmpty) {
        await _player.setSubtitleTrack(avail.first);
      } else {
        final adj = SubTranslator.findAdjacentSrt(_currentItem.path);
        if (adj != null) {
          await _player.setSubtitleTrack(SubtitleTrack.uri(adj.path));
        }
      }
    }
    final label = mode == SubLanguageMode.hinglish ? 'Live Hinglish Sub On' : 'Live Hindi Sub On';
    _flashOsd(label, Icons.translate_rounded);
  }

  Future<void> _oneClickHinglish() async {
    if (_liveSubMode == SubLanguageMode.hinglish) {
      await _setLiveSubMode(null);
      return;
    }
    final adj = SubTranslator.findAdjacentSrt(_currentItem.path);
    if (adj != null) {
      await _convertSrtToHindi(mode: SubLanguageMode.hinglish);
      return;
    }
    final tracks = _player.state.tracks.subtitle
        .where((t) => t.id != 'no' && t.id != 'auto')
        .toList();
    if (tracks.isNotEmpty) {
      await _setLiveSubMode(SubLanguageMode.hinglish);
    } else {
      await _convertSrtToHindi(mode: SubLanguageMode.hinglish);
    }
  }

  Future<void> _convertSrtToHindi({SubLanguageMode mode = SubLanguageMode.hinglish}) async {
    if (_translatingSub) return;
    setState(() => _translatingSub = true);
    _flashOsd('Finding & converting subtitle to Hinglish...', Icons.translate_rounded);
    try {
      final tempDir = await getTemporaryDirectory();
      File? srtFile = SubTranslator.findAdjacentSrt(_currentItem.path);
      if (srtFile == null) {
        final dlSrt = File('${tempDir.path}/online_fetch.srt');
        final fetched = await SubTranslator.fetchOnlineEnglishSrt(_currentItem.path, dlSrt);
        if (fetched) {
          srtFile = dlSrt;
        }
      }
      if (srtFile == null) {
        if (mounted) setState(() => _translatingSub = false);
        final picked = await FilePicker.pickFiles(
          type: FileType.custom,
          allowedExtensions: ['srt', 'vtt', 'ass', 'ssa'],
        );
        if (picked.isEmpty || picked.first.path == null) {
          if (mounted) {
            _flashOsd('No .srt file — try Live Hinglish!', Icons.translate_rounded);
          }
          return;
        }
        srtFile = File(picked.first.path!);
        if (mounted) setState(() => _translatingSub = true);
      }

      final baseName = _currentItem.name.replaceAll(RegExp(r'\.[^.]+$'), '');
      final (outFile, online) = await SubTranslator.translateSrtToHindi(
        srtFile,
        fallbackDir: tempDir.path,
        mode: mode,
      );
      // Save canonical per-movie copy for instant offline auto-load next time
      final namedCopy = File('${tempDir.path}/$baseName.hinglish.srt');
      if (outFile.path != namedCopy.path) {
        await outFile.copy(namedCopy.path);
      }
      if (_liveSubMode != null) {
        setState(() {
          _liveSubMode = null;
          _liveSubText = '';
        });
      }
      await _player.setSubtitleTrack(SubtitleTrack.uri(namedCopy.path));
      if (mounted) {
        _flashOsd(
          online ? 'Hinglish Subtitles Loaded' : 'Offline Fallback Subtitles Loaded',
          Icons.subtitles_rounded,
        );
      }
    } catch (e) {
      if (mounted) {
        _flashOsd('Subtitle convert failed', Icons.error_outline_rounded);
      }
    } finally {
      if (mounted) {
        setState(() => _translatingSub = false);
      }
    }
  }

  void _showSubtitleSheet() {
    final tracks = _player.state.tracks.subtitle
        .where((t) => t.id != 'auto' && t.id != 'no')
        .toList();
    final active = _player.state.track.subtitle;
    final engTrack = tracks.cast<SubtitleTrack?>().firstWhere(
          (t) =>
              t != null &&
              !(t.title ?? '').toLowerCase().contains('hinglish') &&
              ['en', 'eng', 'und', ''].contains((t.language ?? '').toLowerCase()),
          orElse: () => tracks.isNotEmpty ? tracks.first : null,
        );
    final isOff = active.id == 'no' && _liveSubMode == null && !_dualSubMode;
    final isEngOnly = engTrack != null && active.id == engTrack.id && _liveSubMode == null && !_dualSubMode;
    final isHinglishOnly = _liveSubMode == SubLanguageMode.hinglish && !_dualSubMode;
    final isDual = _dualSubMode;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF101726),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: Icon(
                  isOff ? Icons.check_circle : Icons.circle_outlined,
                  color: isOff ? const Color(0xFF00D4FF) : Colors.white54,
                ),
                title: const Text('Off', style: TextStyle(color: Colors.white)),
                onTap: () async {
                  Navigator.pop(context);
                  setState(() {
                    _dualSubMode = false;
                    _dualSubEngText = '';
                  });
                  await _setLiveSubMode(null);
                  await _player.setSubtitleTrack(SubtitleTrack.no());
                },
              ),
              if (engTrack != null)
                ListTile(
                  leading: Icon(
                    isEngOnly ? Icons.check_circle : Icons.circle_outlined,
                    color: isEngOnly ? const Color(0xFF00D4FF) : Colors.white54,
                  ),
                  title: const Text('English (Original)', style: TextStyle(color: Colors.white)),
                  onTap: () async {
                    Navigator.pop(context);
                    setState(() {
                      _dualSubMode = false;
                      _dualSubEngText = '';
                    });
                    await _setLiveSubMode(null);
                    await _player.setSubtitleTrack(engTrack);
                  },
                ),
              ListTile(
                leading: Icon(
                  isHinglishOnly ? Icons.check_circle : Icons.circle_outlined,
                  color: isHinglishOnly ? const Color(0xFF34D399) : Colors.white54,
                ),
                title: const Text('Hinglish', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                onTap: () async {
                  Navigator.pop(context);
                  setState(() {
                    _dualSubMode = false;
                    _dualSubEngText = '';
                  });
                  if (tracks.isNotEmpty) {
                    if (engTrack != null) await _player.setSubtitleTrack(engTrack);
                    await _setLiveSubMode(SubLanguageMode.hinglish);
                  } else {
                    await _convertSrtToHindi(mode: SubLanguageMode.hinglish);
                  }
                },
              ),
              ListTile(
                leading: Icon(
                  isDual ? Icons.check_circle : Icons.circle_outlined,
                  color: isDual ? const Color(0xFF38F2FF) : Colors.white54,
                ),
                title: const Text('Dual (English + Hinglish)', style: TextStyle(color: Colors.white)),
                onTap: () async {
                  Navigator.pop(context);
                  if (engTrack != null) {
                    await _player.setSubtitleTrack(engTrack);
                  }
                  setState(() => _dualSubMode = true);
                  await _setLiveSubMode(SubLanguageMode.hinglish);
                  if (tracks.isEmpty) {
                    await _convertSrtToHindi(mode: SubLanguageMode.hinglish);
                  }
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showPlaylistSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF0E1524),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (_) => SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
              child: Row(
                children: [
                  Text(
                    'Up Next (${_currentIndex + 1}/${widget.queue.length})',
                    style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: widget.queue.length,
                itemBuilder: (_, idx) {
                  final item = widget.queue[idx];
                  final active = idx == _currentIndex;
                  return ListTile(
                    leading: Icon(
                      active ? Icons.play_circle_filled : Icons.movie_outlined,
                      color: active ? const Color(0xFF00D4FF) : Colors.white54,
                    ),
                    title: Text(
                      item.displayName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: active ? const Color(0xFF38F2FF) : Colors.white,
                        fontWeight: active ? FontWeight.bold : FontWeight.normal,
                      ),
                    ),
                    subtitle: Text(
                      '${item.sizeLabel}${item.resolutionTag.isNotEmpty ? " • ${item.resolutionTag}" : ""}',
                      style: const TextStyle(color: Colors.white54, fontSize: 12),
                    ),
                    onTap: () async {
                      Navigator.pop(context);
                      await _saveCurrentPosition();
                      setState(() => _currentIndex = idx);
                      await _openCurrent();
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _cycleAbLoop() {
    setState(() {
      if (_abStartMs == null) {
        _abStartMs = _position.inMilliseconds;
        _flashOsd('A–B: Point A set (${formatDurationMs(_abStartMs!)})', Icons.repeat_rounded);
      } else if (_abEndMs == null) {
        final b = _position.inMilliseconds;
        if (b <= _abStartMs! + 500) {
          _flashOsd('Point B must be after A', Icons.info_outline);
          return;
        }
        _abEndMs = b;
        _flashOsd('A–B Loop ON', Icons.repeat_on_rounded);
      } else {
        _abStartMs = null;
        _abEndMs = null;
        _flashOsd('A–B Loop Cleared', Icons.repeat_rounded);
      }
    });
  }

  void _showSpeedSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF101726),
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Playback Speed: ${_speed.toStringAsFixed(2)}x',
                  style: const TextStyle(color: Color(0xFF38F2FF), fontWeight: FontWeight.bold, fontSize: 16),
                ),
                const SizedBox(height: 8),
                Slider(
                  value: _speed.clamp(0.25, 4.0),
                  min: 0.25,
                  max: 4.0,
                  divisions: 75,
                  activeColor: const Color(0xFF00D4FF),
                  onChanged: (v) async {
                    final rounded = (v * 20).round() / 20.0;
                    setSheet(() => _speed = rounded);
                    setState(() => _speed = rounded);
                    await _player.setRate(rounded);
                  },
                ),
                Wrap(
                  spacing: 8,
                  children: [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0].map((s) {
                    final active = (_speed - s).abs() < 0.01;
                    return ActionChip(
                      backgroundColor: active ? const Color(0xFF083344) : const Color(0xFF182132),
                      label: Text('${s == s.roundToDouble() ? s.toInt() : s}x', style: TextStyle(color: active ? const Color(0xFF38F2FF) : Colors.white)),
                      onPressed: () async {
                        setSheet(() => _speed = s);
                        setState(() => _speed = s);
                        await _player.setRate(s);
                      },
                    );
                  }).toList(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _cycleSpeed() async {
    _showSpeedSheet();
  }

  void _cycleAspect() {
    final opts = AspectOption.values;
    final next = opts[(_aspect.index + 1) % opts.length];
    setState(() => _aspect = next);
    _flashOsd('Screen: ${next.label}', Icons.aspect_ratio_rounded);
  }

  void _cycleLoop() {
    const opts = LoopMode.values;
    final next = opts[(_loopMode.index + 1) % opts.length];
    setState(() => _loopMode = next);
    _flashOsd('Loop: ${next.name.toUpperCase()}', Icons.repeat_rounded);
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    _osdTimer?.cancel();
    _saveTimer?.cancel();
    _unlockHintTimer?.cancel();
    _holdTimer?.cancel();
    _sleepTimer?.cancel();
    _queuedPreviewMs = null;
    _posVN.dispose();
    _sliderVN.dispose();
    _previewVN.dispose();
    _lib.setPipListener(null);
    for (final s in _subs) {
      s.cancel();
    }
    _saveCurrentPosition();
    _previewPlayer.dispose();
    _player.dispose();
    ScreenBrightness.instance.resetApplicationScreenBrightness().catchError((_) {});
    WakelockPlus.disable().catchError((_) {});
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final durMs = math.max(1, _duration.inMilliseconds);

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          // 1. Hardware-Accelerated libmpv Video Surface (Pinch-to-Zoom + Pan + 4 MX Screen Modes)
          Positioned.fill(
            child: Center(
              child: Transform.translate(
              offset: _pan,
              child: Transform.scale(
                scale: _zoom,
                child: () {
                  final videoWidget = Video(
                    controller: _videoController,
                    fit: _aspect.boxFit,
                    filterQuality: FilterQuality.high,
                    controls: NoVideoControls,
                    subtitleViewConfiguration: SubtitleViewConfiguration(
                      visible: _liveSubMode == null,
                      style: TextStyle(
                        height: 1.35,
                        fontSize: _subSize,
                        color: Color(int.parse(_subColorHex.replaceFirst('#', '0x'))),
                        backgroundColor: Color(int.parse(_subBackHex.replaceFirst('#', '0x'))),
                      ),
                    ),
                  );
                  if (_aspect == AspectOption.original) {
                    final vw = _player.state.width ?? 0;
                    final vh = _player.state.height ?? 0;
                    final dpr = MediaQuery.of(context).devicePixelRatio;
                    if (vw > 0 && vh > 0 && dpr > 0) {
                      return OverflowBox(
                        maxWidth: double.infinity,
                        maxHeight: double.infinity,
                        child: SizedBox(
                          width: vw / dpr,
                          height: vh / dpr,
                          child: videoWidget,
                        ),
                      );
                    }
                  }
                  return videoWidget;
                }(),
              ),
            ),
          ),
          ),

          // Soft AMOLED Eye Care Vignette (zero GPU shader cost, OLED battery friendly)
          if (_amoledEyeCareOn && !_isInPip)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: Alignment.center,
                      radius: 0.92,
                      colors: [
                        Colors.transparent,
                        Colors.black.withValues(alpha: 0.28),
                      ],
                      stops: const [0.58, 1.0],
                    ),
                  ),
                ),
              ),
            ),

          if (_dualSubMode && _dualSubEngText.isNotEmpty && !_isInPip)
            Positioned(
              left: 24,
              right: 24,
              top: _showControls ? 74 : 24,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      _dualSubEngText,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        height: 1.25,
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ),

          if (_liveSubMode != null && _liveSubText.isNotEmpty && !_isInPip)
            Positioned(
              left: 24,
              right: 24,
              bottom: _showControls ? 96 : 28,
              child: IgnorePointer(
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: Color(int.parse(_subBackHex.replaceFirst('#', '0x'))),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      _liveSubText,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        height: 1.35,
                        fontSize: (_subSize * 0.45).clamp(14.0, 28.0),
                        fontWeight: FontWeight.w600,
                        color: Color(int.parse(_subColorHex.replaceFirst('#', '0x'))),
                      ),
                    ),
                  ),
                ),
              ),
            ),

          // 2. Full-screen MX Player Touch Gesture Surface (Tap, DoubleTap, Swipe, Pinch-to-Zoom + Instant 220ms Hold 2x/3x/4x)
          Positioned.fill(
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (e) {
                if (_isLocked || _isInPip || _holdPointerId != null) return;
                _holdPointerId = e.pointer;
                _holdStartX = e.position.dx;
                _holdStartY = e.position.dy;
                _holdTimer?.cancel();
                _holdTimer = Timer(const Duration(milliseconds: 220), () {
                  if (!mounted || _holdPointerId == null || _dragMode != null) return;
                  _preHoldSpeed = _speed;
                  _holdSpeed = 2.0;
                  setState(() => _hold2xActive = true);
                  _setSpeedInstant(2.0);
                });
              },
              onPointerMove: (e) {
                if (e.pointer != _holdPointerId) return;
                final dx = e.position.dx - _holdStartX;
                final dy = e.position.dy - _holdStartY;
                if (!_hold2xActive) {
                  if (dx.abs() > 14 || dy.abs() > 14) {
                    _holdTimer?.cancel();
                  }
                  return;
                }
                final target = dx >= 105 ? 4.0 : (dx >= 45 ? 3.0 : 2.0);
                if (target != _holdSpeed) {
                  setState(() => _holdSpeed = target);
                  _setSpeedInstant(target);
                }
              },
              onPointerUp: (e) {
                if (e.pointer == _holdPointerId) _cancelHoldSpeed();
              },
              onPointerCancel: (e) {
                if (e.pointer == _holdPointerId) _cancelHoldSpeed();
              },
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: () {
                  if (_isInPip || _hold2xActive) return;
                  if (_isLocked) {
                    _onLockedTap();
                  } else {
                    setState(() => _showControls = !_showControls);
                    if (_showControls) _resetHideTimer();
                  }
                },
                onDoubleTapDown: (d) {
                  if (_isLocked || _isInPip || _hold2xActive) return;
                  final x = d.localPosition.dx;
                  if (x < size.width * 0.35) {
                    _seekBy(-10);
                  } else if (x > size.width * 0.65) {
                    _seekBy(10);
                  } else {
                    _player.playOrPause();
                    _flashOsd(
                      _isPlaying ? 'Paused' : 'Playing',
                      _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    );
                  }
                },
                onDoubleTap: () {},
                onScaleStart: (d) => _onScaleStart(d, size.width),
                onScaleUpdate: (d) => _onScaleUpdate(d, size),
                onScaleEnd: (_) => _onDragEnd(),
              ),
            ),
          ),

          if (_hold2xActive && !_isInPip)
            Positioned(
              top: 26,
              left: 0,
              right: 0,
              child: Center(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.78),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: const Color(0xFF00D4FF)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.fast_forward_rounded, color: Color(0xFF00D4FF), size: 18),
                      const SizedBox(width: 6),
                      Text(
                        _holdSpeed < 4.0
                            ? '${_holdSpeed.toInt()}.0x  →  slide for ${(_holdSpeed + 1).toInt()}x'
                            : '4.0x MAX Speed',
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          if (_zoom > 1.05 && _showControls && !_isLocked && !_isInPip)
            Positioned(
              right: 16,
              bottom: 108,
              child: ActionChip(
                backgroundColor: Colors.black87,
                side: const BorderSide(color: Color(0xFF00D4FF)),
                avatar: const Icon(Icons.zoom_out_map_rounded, color: Color(0xFF00D4FF), size: 16),
                label: Text('Zoom ${_zoom.toStringAsFixed(1)}x (Reset)', style: const TextStyle(color: Colors.white, fontSize: 12)),
                onPressed: () => setState(() {
                  _zoom = 1.0;
                  _pan = Offset.zero;
                }),
              ),
            ),

          if (!_isLocked && !_isInPip)
            Positioned.fill(
              child: IgnorePointer(
                child: ValueListenableBuilder<({bool show, int ms})>(
                  valueListenable: _previewVN,
                  builder: (context, prev, previewChild) {
                    final ratio = (prev.ms / durMs).clamp(0.0, 1.0);
                    return Stack(
                      children: [
                        Positioned(
                          left: prev.show
                              ? (_isSeeking
                                  ? ((size.width - 196) * ratio).clamp(12.0, math.max(12.0, size.width - 208.0))
                                  : (size.width - 196) * 0.5)
                              : -400.0,
                          bottom: prev.show ? (_isSeeking ? 112.0 : 42.0) : -400.0,
                          child: Opacity(
                            opacity: prev.show ? 1.0 : 0.0,
                            child: Container(
                              width: 196,
                              padding: const EdgeInsets.all(4),
                              decoration: BoxDecoration(
                                color: const Color(0xFF090E17),
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: const Color(0xFF00D4FF), width: 1.5),
                                boxShadow: const [BoxShadow(color: Colors.black87, blurRadius: 12)],
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  previewChild!,
                                  const SizedBox(height: 4),
                                  Text(
                                    formatDurationMs(prev.ms),
                                    style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SizedBox(
                      width: 186,
                      height: 104,
                      child: Video(
                        controller: _previewVideoController,
                        width: 186,
                        height: 104,
                        fit: BoxFit.cover,
                        filterQuality: FilterQuality.low,
                        controls: NoVideoControls,
                        subtitleViewConfiguration: const SubtitleViewConfiguration(visible: false),
                      ),
                    ),
                  ),
                ),
              ),
            ),

          if (_isBuffering)
            const Center(
              child: CircularProgressIndicator(color: Color(0xFF00D4FF)),
            ),

          // 3. MX Player Center OSD (Brightness / Volume / Seek / Speed)
          if (_osdText != null)
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.42),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.16)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_osdIcon != null)
                      Icon(_osdIcon, color: const Color(0xFF00D4FF), size: 30),
                    const SizedBox(height: 6),
                    Text(
                      _osdText!,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    if (_osdMeterValue != null) ...[
                      const SizedBox(height: 8),
                      SizedBox(
                        width: 130,
                        child: LinearProgressIndicator(
                          value: _osdMeterValue,
                          minHeight: 5,
                          backgroundColor: Colors.white24,
                          color: const Color(0xFF00D4FF),
                          borderRadius: BorderRadius.circular(4),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),

          // 4. Screen Lock Floating Unlock Pill
          if (_isLocked && _showUnlockHint)
            Positioned(
              left: 20,
              bottom: 24,
              child: ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.black87,
                  foregroundColor: const Color(0xFF00D4FF),
                  side: const BorderSide(color: Color(0xFF00D4FF)),
                ),
                onPressed: _toggleLock,
                icon: const Icon(Icons.lock_open_rounded),
                label: const Text('Unlock Screen'),
              ),
            ),

          // 5. Top Bar Overlay
          if (_showControls && !_isLocked && !_isInPip)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(10, 8, 12, 12),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.40),
                      Colors.transparent,
                    ],
                  ),
                ),
                child: SafeArea(
                  bottom: false,
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                        onPressed: () => Navigator.pop(context),
                      ),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _currentItem.displayName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 15,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text(
                              '${_currentIndex + 1}/${widget.queue.length}  •  $_decoderLabel • $_fpsModeLabel HD',
                              style: const TextStyle(color: Color(0xFF38F2FF), fontSize: 11),
                            ),
                          ],
                        ),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        onPressed: _cycleDecoder,
                        child: Text(
                          _decoderIdx == 0 ? 'HW' : (_decoderIdx == 1 ? 'HW+' : 'SW'),
                          style: const TextStyle(
                            color: Color(0xFF38F2FF),
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Audio Track',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.audiotrack_rounded, color: Colors.white, size: 20),
                        onPressed: _showAudioSheet,
                      ),
                      IconButton(
                        tooltip: 'Subtitles & Hinglish',
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          Icons.subtitles_rounded,
                          color: _liveSubMode != null ? const Color(0xFF34D399) : Colors.white,
                          size: 20,
                        ),
                        onPressed: _showSubtitleSheet,
                      ),
                      IconButton(
                        tooltip: 'Rotate',
                        visualDensity: VisualDensity.compact,
                        icon: const Icon(Icons.screen_rotation_rounded, color: Colors.white, size: 20),
                        onPressed: _toggleOrientation,
                      ),
                      PopupMenuButton<String>(
                        tooltip: 'More Options',
                        icon: const Icon(Icons.more_vert_rounded, color: Colors.white, size: 20),
                        color: const Color(0xFF101726),
                        onSelected: (v) async {
                          if (v == 'hinglish') {
                            await _oneClickHinglish();
                          } else if (v == 'playlist') {
                            _showPlaylistSheet();
                          } else if (v == 'eq') {
                            _showEqSheet();
                          } else if (v == 'sleep') {
                            _showSleepSheet();
                          } else if (v == 'amoled') {
                            final next = !_amoledEyeCareOn;
                            setState(() => _amoledEyeCareOn = next);
                            try {
                              await (_player.platform as dynamic).setProperty('gamma', next ? '-4' : '0');
                            } catch (_) {}
                            _flashOsd(next ? 'AMOLED Eye Care: Soft ON' : 'AMOLED Eye Care: OFF', Icons.remove_red_eye_rounded);
                          } else if (v == 'ab') {
                            _cycleAbLoop();
                          } else if (v == 'shuffle') {
                            setState(() => _shuffleEnabled = !_shuffleEnabled);
                            _flashOsd(_shuffleEnabled ? 'Shuffle ON' : 'Shuffle OFF', Icons.shuffle_rounded);
                          } else if (v == 'pip') {
                            _lib.enterPip();
                          } else if (v == 'snap') {
                            _captureScreenshot();
                          } else if (v == 'dec') {
                            _cycleDecoder();
                          } else if (v == 'intro') {
                            _showIntroSheet();
                          }
                        },
                        itemBuilder: (_) => [
                          PopupMenuItem(
                            value: 'hinglish',
                            child: Text(
                              _liveSubMode == SubLanguageMode.hinglish ? 'Turn Off Live Hinglish' : '1-Tap Hinglish Subtitle ⚡',
                              style: const TextStyle(color: Color(0xFF34D399), fontWeight: FontWeight.bold),
                            ),
                          ),
                          const PopupMenuItem(value: 'playlist', child: Text('Playlist / Up Next', style: TextStyle(color: Colors.white))),
                          PopupMenuItem(value: 'eq', child: Text('Audio EQ (${_eqNames[_eqPreset] ?? "Off"})', style: const TextStyle(color: Colors.white))),
                          const PopupMenuItem(value: 'sleep', child: Text('Sleep Timer', style: TextStyle(color: Colors.white))),
                          PopupMenuItem(
                            value: 'amoled',
                            child: Text(
                              'AMOLED Eye Care: ${_amoledEyeCareOn ? "ON" : "OFF"}',
                              style: TextStyle(color: _amoledEyeCareOn ? const Color(0xFF38F2FF) : Colors.white),
                            ),
                          ),
                          PopupMenuItem(
                            value: 'ab',
                            child: Text(
                              _abStartMs == null
                                  ? 'A–B Repeat: Set Point A'
                                  : (_abEndMs == null ? 'A–B Repeat: Set Point B' : 'A–B Repeat: Clear'),
                              style: TextStyle(color: _abEndMs != null ? const Color(0xFF38F2FF) : Colors.white),
                            ),
                          ),
                          PopupMenuItem(
                            value: 'shuffle',
                            child: Text(
                              'Shuffle: ${_shuffleEnabled ? "ON" : "OFF"}',
                              style: TextStyle(color: _shuffleEnabled ? const Color(0xFF38F2FF) : Colors.white),
                            ),
                          ),
                          const PopupMenuItem(value: 'pip', child: Text('Picture in Picture', style: TextStyle(color: Colors.white))),
                          const PopupMenuItem(value: 'snap', child: Text('Screenshot', style: TextStyle(color: Colors.white))),
                          PopupMenuItem(value: 'dec', child: Text('Decoder: $_decoderLabel', style: const TextStyle(color: Colors.white))),
                          PopupMenuItem(value: 'intro', child: Text('Skip Intro (+${_currentIntroSeconds()}s)', style: const TextStyle(color: Colors.white))),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // 6. Bottom MX Controls Overlay
          if (_showControls && !_isLocked && !_isInPip)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.44),
                      Colors.transparent,
                    ],
                  ),
                ),
                child: SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Seek row (isolated via ValueNotifier so playback ticks never rebuild video surface)
                      ValueListenableBuilder<Duration>(
                        valueListenable: _posVN,
                        builder: (context, pos, _) {
                          final posMs = pos.inMilliseconds.clamp(0, durMs);
                          return ValueListenableBuilder<double>(
                            valueListenable: _sliderVN,
                            builder: (context, dragVal, _) {
                              final sliderVal = _isSeeking ? dragVal : (posMs / durMs).clamp(0.0, 1.0);
                              return Row(
                                children: [
                                  Text(
                                    formatDurationMs(
                                      _isSeeking ? (dragVal * durMs).round() : posMs,
                                    ),
                                    style: const TextStyle(color: Colors.white, fontSize: 12),
                                  ),
                                  Expanded(
                                    child: SliderTheme(
                                      data: SliderTheme.of(context).copyWith(
                                        trackHeight: 3.0,
                                        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6.5),
                                      ),
                                      child: Slider(
                                        value: sliderVal,
                                        activeColor: const Color(0xCC38F2FF),
                                        inactiveColor: Colors.white24,
                                        onChangeStart: (v) {
                                          _hideTimer?.cancel();
                                          _isSeeking = true;
                                          _sliderVN.value = v;
                                          _requestSeekPreview((v * durMs).round());
                                        },
                                        onChanged: (v) {
                                          _sliderVN.value = v;
                                          _requestSeekPreview((v * durMs).round());
                                        },
                                        onChangeEnd: (v) async {
                                          final target = Duration(milliseconds: (v * durMs).round());
                                          _seekLockUntil = DateTime.now().add(const Duration(milliseconds: 900));
                                          _hideSeekPreview();
                                          _position = target;
                                          _isSeeking = false;
                                          _posVN.value = target;
                                          await _fastSeek(target);
                                          _resetHideTimer();
                                        },
                                      ),
                                    ),
                                  ),
                                  GestureDetector(
                                    onTap: () => setState(() => _showRemainingTime = !_showRemainingTime),
                                    child: Text(
                                      _showRemainingTime
                                          ? '-${formatDurationMs(math.max(0, durMs - posMs))}'
                                          : formatDurationMs(durMs),
                                      style: const TextStyle(color: Colors.white70, fontSize: 12),
                                    ),
                                  ),
                                ],
                              );
                            },
                          );
                        },
                      ),

                      // MX Transport & Quick Pills Row (Dead-Center Play Cluster)
                      SizedBox(
                        height: 56,
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            Align(
                              alignment: Alignment.centerLeft,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  IconButton(
                                    tooltip: 'Lock Screen',
                                    visualDensity: VisualDensity.compact,
                                    icon: const Icon(Icons.lock_outline_rounded, color: Colors.white),
                                    onPressed: _toggleLock,
                                  ),
                                  TextButton(
                                    style: TextButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(horizontal: 6),
                                      minimumSize: Size.zero,
                                    ),
                                    onPressed: _cycleSpeed,
                                    child: Text(
                                      '${_speed}x',
                                      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                                    ),
                                  ),
                                  TextButton(
                                    style: TextButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(horizontal: 6),
                                      minimumSize: Size.zero,
                                    ),
                                    onPressed: _cycleAspect,
                                    child: Text(
                                      _aspect.label.split(' ').first,
                                      style: const TextStyle(color: Color(0xFF38F2FF), fontWeight: FontWeight.bold, fontSize: 13),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(
                                    Icons.skip_previous_rounded,
                                    color: _hasPrev ? Colors.white : Colors.white30,
                                    size: 30,
                                  ),
                                  onPressed: _hasPrev ? _playPrev : null,
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.replay_10_rounded, color: Colors.white, size: 26),
                                  onPressed: () => _seekBy(-10),
                                ),
                                const SizedBox(width: 4),
                                Container(
                                  decoration: BoxDecoration(
                                    color: Colors.black.withValues(alpha: 0.24),
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: Colors.white.withValues(alpha: 0.65),
                                      width: 1.5,
                                    ),
                                  ),
                                  child: IconButton(
                                    icon: Icon(
                                      _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                      color: Colors.white.withValues(alpha: 0.95),
                                      size: 32,
                                    ),
                                    onPressed: () {
                                      _player.playOrPause();
                                      _resetHideTimer();
                                    },
                                  ),
                                ),
                                const SizedBox(width: 4),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: const Icon(Icons.forward_10_rounded, color: Colors.white, size: 26),
                                  onPressed: () => _seekBy(10),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  icon: Icon(
                                    Icons.skip_next_rounded,
                                    color: _hasNext ? Colors.white : Colors.white30,
                                    size: 30,
                                  ),
                                  onPressed: _hasNext ? () => _playNext() : null,
                                ),
                              ],
                            ),
                            Align(
                              alignment: Alignment.centerRight,
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  TextButton(
                                    style: TextButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      minimumSize: Size.zero,
                                    ),
                                    onPressed: _cycleFpsMode,
                                    child: Text(
                                      _fpsModeLabel,
                                      style: TextStyle(
                                        color: _fpsModeIdx == 0 ? Colors.white70 : const Color(0xFF38F2FF),
                                        fontWeight: FontWeight.bold,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'Loop',
                                    visualDensity: VisualDensity.compact,
                                    icon: Icon(
                                      _loopMode == LoopMode.one
                                          ? Icons.repeat_one_rounded
                                          : Icons.repeat_rounded,
                                      color: _loopMode == LoopMode.off
                                          ? Colors.white70
                                          : const Color(0xFF00D4FF),
                                    ),
                                    onPressed: _cycleLoop,
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
