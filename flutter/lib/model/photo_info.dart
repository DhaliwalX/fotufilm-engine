// What a photo's file says of itself, read by the engine without decoding its picture
// (`photoInfo`, Sources/FotufilmHost/HostPhotoInfo.swift): its size, when and how it was taken,
// and a movie's length. What a file does not say is null.
import 'capture.dart';
import 'desk.dart' show deskMoment;
import 'editor.dart';
import 'library_model.dart';

class PhotoInfo {
  const PhotoInfo(
      {this.width, this.height, this.taken, this.colorProfile, this.capture, this.duration, this.frameRate});

  factory PhotoInfo.fromJson(Json json) => PhotoInfo(
        width: (json['width'] as num?)?.toInt(),
        height: (json['height'] as num?)?.toInt(),
        taken: _taken(json['taken'] as String?),
        colorProfile: json['colorProfile'] as String?,
        capture: CaptureInfo.of(json),
        duration: (json['duration'] as num?)?.toDouble(),
        frameRate: (json['frameRate'] as num?)?.toDouble(),
      );

  /// Upright.
  final int? width, height;

  /// By the camera's own clock.
  final DateTime? taken;
  final String? colorProfile;
  final CaptureInfo? capture;

  /// Seconds, and frames per second.
  final double? duration, frameRate;

  /// Exif's "2026:12:14 15:41:02"; a camera whose clock was never set writes zeros.
  static DateTime? _taken(String? text) {
    final parts = RegExp(r'^(\d{4}):(\d\d):(\d\d) (\d\d):(\d\d):(\d\d)').firstMatch(text ?? '');
    if (parts == null) return null;
    final [year, month, day, hour, minute, second] = [
      for (var i = 1; i <= 6; i++) int.parse(parts[i]!),
    ];
    return year == 0 || month == 0 || day == 0 ? null : DateTime(year, month, day, hour, minute, second);
  }
}

/// The facts of a photo beside how it was taken, each under its name.
List<(String, String)> photoFacts(LibraryPhoto photo, PhotoInfo? info) {
  final dot = photo.name.lastIndexOf('.');
  return [
    if (info?.taken case final taken?)
      ('Taken', deskMoment(taken))
    else
      ('File Date', deskMoment(DateTime.fromMillisecondsSinceEpoch(photo.modified))),
    if ((info?.width, info?.height) case (final width?, final height?)) ...[
      ('Dimensions', '$width × $height'),
      if (photo.kind != 'video' && width * height >= 50000)
        ('Resolution', '${(width * height / 1e6).toStringAsFixed(1)} MP'),
    ],
    if (info?.duration case final seconds?) ('Length', _length(seconds)),
    if (info?.frameRate case final rate? when rate > 0)
      ('Frame Rate', '${rate.toStringAsFixed(rate == rate.roundToDouble() ? 0 : 2)} fps'),
    if (info?.colorProfile case final profile? when photo.kind != 'raw') ('Color', profile),
    if (dot > 0)
      ('Kind', '${photo.name.substring(dot + 1).toUpperCase()}${photo.kind == 'raw' ? ' camera RAW' : ''}'),
    ('File Size', fileSize(photo.size)),
  ];
}

/// "1:04:09", "0:32".
String _length(double seconds) {
  final whole = seconds.round(), hours = whole ~/ 3600, minutes = whole ~/ 60 % 60;
  String two(int n) => '$n'.padLeft(2, '0');
  return hours > 0 ? '$hours:${two(minutes)}:${two(whole % 60)}' : '$minutes:${two(whole % 60)}';
}

/// "812 KB", "28.4 MB", as the Finder counts them.
String fileSize(int bytes) {
  if (bytes < 1000000) return '${(bytes / 1000).ceil()} KB';
  final large = bytes >= 1000000000;
  return '${(bytes / (large ? 1e9 : 1e6)).toStringAsFixed(large ? 2 : 1)} ${large ? 'GB' : 'MB'}';
}
