// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

/// Controls how image metadata (EXIF / XMP / IPTC / PNG text chunks) is treated
/// before uploading photos to Friendica or Mastodon.
enum ExifStripMode {
  /// Keep all original metadata intact.
  none,

  /// Remove GPS location data while preserving camera settings (make, model,
  /// lens, aperture, shutter speed, ISO, orientation) and ICC color profiles.
  gpsOnly,

  /// Remove all EXIF, XMP, IPTC, and comment metadata (preserving ICC color
  /// profiles and a minimal Orientation tag if needed so portrait photos stay upright).
  all,
}

/// Parsed photographic EXIF metadata extracted from a JPEG or PNG image.
class PhotoExifData {
  const PhotoExifData({
    this.make,
    this.model,
    this.lensModel,
    this.exposureTime,
    this.fNumber,
    this.iso,
    this.focalLength,
    this.focalLength35mm,
    this.dateTimeOriginal,
    this.software,
    this.orientation,
    this.hasGps = false,
    this.gpsLatitude,
    this.gpsLongitude,
  });

  final String? make;
  final String? model;
  final String? lensModel;
  final String? exposureTime;
  final String? fNumber;
  final int? iso;
  final String? focalLength;
  final int? focalLength35mm;
  final String? dateTimeOriginal;
  final String? software;
  final int? orientation;
  final bool hasGps;
  final double? gpsLatitude;
  final double? gpsLongitude;

  /// Human-friendly camera title without duplicating the manufacturer prefix.
  String get cameraDisplayName {
    final m = make?.trim() ?? '';
    final mod = model?.trim() ?? '';
    if (m.isEmpty) return mod;
    if (mod.isEmpty) return m;
    if (mod.toLowerCase().startsWith(m.toLowerCase())) return mod;
    return '$m $mod';
  }

  /// Compact badges for quick photographer glance (e.g. `35 mm`, `f/1.8`, `1/250 s`, `ISO 400`).
  List<String> get exposureChips {
    final chips = <String>[];
    if (focalLength != null && focalLength!.isNotEmpty) {
      if (focalLength35mm != null &&
          focalLength35mm! > 0 &&
          focalLength != '$focalLength35mm mm') {
        chips.add('$focalLength (${focalLength35mm}mm eq.)');
      } else {
        chips.add(focalLength!);
      }
    }
    if (fNumber != null && fNumber!.isNotEmpty) chips.add(fNumber!);
    if (exposureTime != null && exposureTime!.isNotEmpty) chips.add(exposureTime!);
    if (iso != null && iso! > 0) chips.add('ISO $iso');
    return chips;
  }

  bool get hasCameraDetails =>
      cameraDisplayName.isNotEmpty ||
      (lensModel?.isNotEmpty ?? false) ||
      exposureChips.isNotEmpty ||
      (dateTimeOriginal?.isNotEmpty ?? false);

  bool get isEmpty => !hasCameraDetails && !hasGps && (software?.isEmpty ?? true);

  /// Compact, GPS-free 1-line photography caption suitable for appending to
  /// Friendica photo descriptions or Mastodon alt-text (since servers strip EXIF).
  String formatCameraCaption() {
    final parts = <String>[];
    if (cameraDisplayName.isNotEmpty) parts.add(cameraDisplayName);
    if (lensModel != null && lensModel!.isNotEmpty) parts.add(lensModel!);
    parts.addAll(exposureChips);
    if (parts.isEmpty) return '';
    return '📷 ${parts.join(' • ')}';
  }

  String? get gpsSummary {
    if (gpsLatitude == null || gpsLongitude == null) return null;
    final latDir = gpsLatitude! >= 0 ? 'N' : 'S';
    final lonDir = gpsLongitude! >= 0 ? 'E' : 'W';
    return '${gpsLatitude!.abs().toStringAsFixed(4)}° $latDir, '
        '${gpsLongitude!.abs().toStringAsFixed(4)}° $lonDir';
  }
}

/// Pure-Dart, zero-dependency EXIF reader and lossless metadata stripper for
/// JPEG and PNG images. Preserves image quality (no re-encoding), ICC color
/// profiles, and non-default smartphone orientation.
class ExifUtils {
  ExifUtils._();

  static const _exifHeader = [0x45, 0x78, 0x69, 0x66, 0x00, 0x00]; // "Exif\0\0"
  static const _xmpHeader = 'http://ns.adobe.com/xap/1.0/';

  /// Parses EXIF camera & GPS tags from raw JPEG or PNG bytes.
  /// Returns `null` if no EXIF block is present or readable.
  static PhotoExifData? parseFromBytes(Uint8List bytes) {
    if (bytes.length < 12) return null;
    final tiffBytes = _extractTiffBytes(bytes);
    if (tiffBytes == null || tiffBytes.length < 8) return null;
    return _parseTiff(tiffBytes);
  }

  /// Fast local file EXIF reader that reads only the first 128 KB so even large
  /// camera originals parse in milliseconds before upload.
  static Future<PhotoExifData?> parseFromFile(File file, {int maxBytes = 131072}) async {
    try {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in file.openRead(0, maxBytes)) {
        builder.add(chunk);
        if (builder.length >= maxBytes) break;
      }
      return parseFromBytes(builder.toBytes());
    } catch (_) {
      return null;
    }
  }

  /// Losslessly strips metadata from JPEG or PNG bytes according to [mode].
  /// Returns the original [bytes] if no changes were needed or format is unsupported.
  static Uint8List stripMetadata(
    Uint8List bytes, {
    ExifStripMode mode = ExifStripMode.all,
  }) {
    if (mode == ExifStripMode.none || bytes.length < 12) return bytes;
    if (_isJpeg(bytes)) {
      return _stripJpeg(bytes, mode);
    }
    if (_isPng(bytes)) {
      return _stripPng(bytes, mode);
    }
    return bytes;
  }

  /// Prepares [file] for upload according to [mode]. If metadata was stripped,
  /// writes a temporary file preserving the original basename so Friendica/Mastodon
  /// keeps the original filename. Callers should delete the returned file when
  /// `isTemp` is true (inside a `finally` block).
  static Future<({File file, bool isTemp, bool stripped})> prepareFileForUpload(
    File file, {
    required ExifStripMode mode,
  }) async {
    if (mode == ExifStripMode.none) {
      return (file: file, isTemp: false, stripped: false);
    }
    try {
      final original = await file.readAsBytes();
      final cleaned = stripMetadata(original, mode: mode);
      if (identical(cleaned, original)) {
        return (file: file, isTemp: false, stripped: false);
      }
      final tmpDir = await Directory.systemTemp.createTemp('rarounic_clean_');
      final baseName = file.uri.pathSegments.isNotEmpty
          ? file.uri.pathSegments.last
          : 'upload.jpg';
      final outFile = File('${tmpDir.path}${Platform.pathSeparator}$baseName');
      await outFile.writeAsBytes(cleaned, flush: true);
      return (file: outFile, isTemp: true, stripped: true);
    } catch (_) {
      return (file: file, isTemp: false, stripped: false);
    }
  }

  /// Best-effort cleanup of a temporary upload file created by [prepareFileForUpload].
  static Future<void> cleanupTempFile(File file) async {
    try {
      final parent = file.parent;
      if (await file.exists()) await file.delete();
      if (parent.path.contains('rarounic_clean_') && await parent.exists()) {
        await parent.delete(recursive: true);
      }
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // Format Detection & TIFF Extraction
  // ---------------------------------------------------------------------------

  static bool _isJpeg(Uint8List b) => b.length >= 4 && b[0] == 0xFF && b[1] == 0xD8;

  static bool _isPng(Uint8List b) =>
      b.length >= 8 &&
      b[0] == 0x89 &&
      b[1] == 0x50 &&
      b[2] == 0x4E &&
      b[3] == 0x47 &&
      b[4] == 0x0D &&
      b[5] == 0x0A &&
      b[6] == 0x1A &&
      b[7] == 0x0A;

  static Uint8List? _extractTiffBytes(Uint8List bytes) {
    if (_isJpeg(bytes)) {
      int pos = 2;
      while (pos + 4 <= bytes.length) {
        if (bytes[pos] != 0xFF) break;
        while (pos < bytes.length && bytes[pos] == 0xFF) {
          pos++;
        }
        if (pos >= bytes.length) break;
        final marker = bytes[pos++];
        if (marker == 0xD9 || marker == 0xDA) break; // EOI or SOS
        if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
          continue;
        }
        if (pos + 2 > bytes.length) break;
        final segLen = (bytes[pos] << 8) | bytes[pos + 1];
        if (segLen < 2 || pos + segLen > bytes.length) break;
        if (marker == 0xE1 && segLen >= 8) {
          final payloadStart = pos + 2;
          if (_matchesBytes(bytes, payloadStart, _exifHeader)) {
            return Uint8List.sublistView(bytes, payloadStart + 6, pos + segLen);
          }
        }
        pos += segLen;
      }
      return null;
    }

    if (_isPng(bytes)) {
      int pos = 8;
      while (pos + 12 <= bytes.length) {
        final len = _readUint32BE(bytes, pos);
        if (pos + 12 + len > bytes.length) break;
        final type = String.fromCharCodes(bytes.sublist(pos + 4, pos + 8));
        if (type == 'eXIf') {
          return Uint8List.sublistView(bytes, pos + 8, pos + 8 + len);
        }
        if (type == 'IEND') break;
        pos += 12 + len;
      }
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // TIFF / EXIF IFD Parser
  // ---------------------------------------------------------------------------

  static PhotoExifData? _parseTiff(Uint8List tiff) {
    if (tiff.length < 8) return null;
    final bool littleEndian;
    if (tiff[0] == 0x49 && tiff[1] == 0x49) {
      littleEndian = true; // 'II'
    } else if (tiff[0] == 0x4D && tiff[1] == 0x4D) {
      littleEndian = false; // 'MM'
    } else {
      return null;
    }

    final bd = ByteData.sublistView(tiff);
    final endian = littleEndian ? Endian.little : Endian.big;
    final magic = bd.getUint16(2, endian);
    if (magic != 42) return null;

    final ifd0Offset = bd.getUint32(4, endian);
    final ifd0 = _readIfd(tiff, bd, ifd0Offset, endian);
    if (ifd0.isEmpty) return null;

    final make = _readAsciiTag(tiff, bd, ifd0[0x010F], endian);
    final model = _readAsciiTag(tiff, bd, ifd0[0x0110], endian);
    final software = _readAsciiTag(tiff, bd, ifd0[0x0131], endian);
    final orientation = _readIntTag(bd, ifd0[0x0112], endian);

    String? lensModel;
    String? exposureTime;
    String? fNumber;
    int? iso;
    String? focalLength;
    int? focalLength35mm;
    String? dateTimeOriginal;

    final exifOffset = _readIntTag(bd, ifd0[0x8769], endian);
    if (exifOffset != null && exifOffset > 0 && exifOffset < tiff.length) {
      final exifIfd = _readIfd(tiff, bd, exifOffset, endian);
      lensModel = _readAsciiTag(tiff, bd, exifIfd[0xA434], endian);
      dateTimeOriginal = _formatExifDate(
        _readAsciiTag(tiff, bd, exifIfd[0x9003], endian) ??
            _readAsciiTag(tiff, bd, ifd0[0x0132], endian),
      );

      final expRat = _readRationalTag(tiff, bd, exifIfd[0x829A], endian);
      if (expRat != null && expRat.$2 != 0 && expRat.$1 > 0) {
        exposureTime = _formatExposure(expRat.$1, expRat.$2);
      }

      final fnRat = _readRationalTag(tiff, bd, exifIfd[0x829D], endian);
      if (fnRat != null && fnRat.$2 != 0 && fnRat.$1 > 0) {
        final f = fnRat.$1 / fnRat.$2;
        fNumber = 'f/${f == f.roundToDouble() ? f.toInt() : f.toStringAsFixed(1)}';
      }

      iso = _readIntTag(bd, exifIfd[0x8827], endian);

      final flRat = _readRationalTag(tiff, bd, exifIfd[0x920A], endian);
      if (flRat != null && flRat.$2 != 0 && flRat.$1 > 0) {
        final mm = flRat.$1 / flRat.$2;
        focalLength = '${mm == mm.roundToDouble() ? mm.toInt() : mm.toStringAsFixed(1)} mm';
      }

      focalLength35mm = _readIntTag(bd, exifIfd[0xA405], endian);
    }

    bool hasGps = false;
    double? gpsLat;
    double? gpsLon;
    final gpsOffset = _readIntTag(bd, ifd0[0x8825], endian);
    if (gpsOffset != null && gpsOffset > 0 && gpsOffset < tiff.length) {
      final gpsIfd = _readIfd(tiff, bd, gpsOffset, endian);
      if (gpsIfd.isNotEmpty) {
        hasGps = true;
        final latRef = _readAsciiTag(tiff, bd, gpsIfd[0x0001], endian)?.toUpperCase();
        final latVals = _readRationalListTag(tiff, bd, gpsIfd[0x0002], endian);
        final lonRef = _readAsciiTag(tiff, bd, gpsIfd[0x0003], endian)?.toUpperCase();
        final lonVals = _readRationalListTag(tiff, bd, gpsIfd[0x0004], endian);
        if (latVals != null && latVals.length >= 3) {
          var v = latVals[0] + latVals[1] / 60.0 + latVals[2] / 3600.0;
          if (latRef == 'S') v = -v;
          if (v.isFinite && v.abs() <= 90) gpsLat = v;
        }
        if (lonVals != null && lonVals.length >= 3) {
          var v = lonVals[0] + lonVals[1] / 60.0 + lonVals[2] / 3600.0;
          if (lonRef == 'W') v = -v;
          if (v.isFinite && v.abs() <= 180) gpsLon = v;
        }
      }
    }

    final parsed = PhotoExifData(
      make: make,
      model: model,
      lensModel: lensModel,
      exposureTime: exposureTime,
      fNumber: fNumber,
      iso: iso,
      focalLength: focalLength,
      focalLength35mm: focalLength35mm,
      dateTimeOriginal: dateTimeOriginal,
      software: software,
      orientation: orientation,
      hasGps: hasGps,
      gpsLatitude: gpsLat,
      gpsLongitude: gpsLon,
    );
    return parsed.isEmpty ? null : parsed;
  }

  static Map<int, _IfdEntry> _readIfd(
    Uint8List tiff,
    ByteData bd,
    int offset,
    Endian endian,
  ) {
    final entries = <int, _IfdEntry>{};
    if (offset < 0 || offset + 2 > tiff.length) return entries;
    final count = bd.getUint16(offset, endian);
    final maxEntries = math.min(count, 256);
    var pos = offset + 2;
    for (int i = 0; i < maxEntries; i++) {
      if (pos + 12 > tiff.length) break;
      final tag = bd.getUint16(pos, endian);
      final type = bd.getUint16(pos + 2, endian);
      final numValues = bd.getUint32(pos + 4, endian);
      final valueOrOffsetPos = pos + 8;
      entries[tag] = _IfdEntry(
        entryPos: pos,
        tag: tag,
        type: type,
        count: numValues,
        valueOffsetPos: valueOrOffsetPos,
      );
      pos += 12;
    }
    return entries;
  }

  static String? _readAsciiTag(
    Uint8List tiff,
    ByteData bd,
    _IfdEntry? entry,
    Endian endian,
  ) {
    if (entry == null || entry.type != 2 || entry.count == 0) return null;
    final len = math.min(entry.count, 512);
    final int dataStart;
    if (entry.count <= 4) {
      dataStart = entry.valueOffsetPos;
    } else {
      dataStart = bd.getUint32(entry.valueOffsetPos, endian);
    }
    if (dataStart < 0 || dataStart + len > tiff.length) return null;
    final raw = tiff.sublist(dataStart, dataStart + len);
    final nul = raw.indexOf(0);
    final slice = nul >= 0 ? raw.sublist(0, nul) : raw;
    final text = String.fromCharCodes(slice).trim();
    return text.isEmpty ? null : text;
  }

  static int? _readIntTag(ByteData bd, _IfdEntry? entry, Endian endian) {
    if (entry == null || entry.count == 0) return null;
    if (entry.type == 3) {
      // SHORT (16-bit)
      return bd.getUint16(entry.valueOffsetPos, endian);
    }
    if (entry.type == 4) {
      // LONG (32-bit)
      return bd.getUint32(entry.valueOffsetPos, endian);
    }
    if (entry.type == 8) {
      // SSHORT
      return bd.getInt16(entry.valueOffsetPos, endian);
    }
    if (entry.type == 9) {
      // SLONG
      return bd.getInt32(entry.valueOffsetPos, endian);
    }
    return null;
  }

  static (int, int)? _readRationalTag(
    Uint8List tiff,
    ByteData bd,
    _IfdEntry? entry,
    Endian endian,
  ) {
    if (entry == null || (entry.type != 5 && entry.type != 10) || entry.count == 0) {
      return null;
    }
    final offset = bd.getUint32(entry.valueOffsetPos, endian);
    if (offset < 0 || offset + 8 > tiff.length) return null;
    if (entry.type == 5) {
      return (bd.getUint32(offset, endian), bd.getUint32(offset + 4, endian));
    }
    return (bd.getInt32(offset, endian), bd.getInt32(offset + 4, endian));
  }

  static List<double>? _readRationalListTag(
    Uint8List tiff,
    ByteData bd,
    _IfdEntry? entry,
    Endian endian,
  ) {
    if (entry == null || entry.type != 5 || entry.count == 0 || entry.count > 16) {
      return null;
    }
    final offset = bd.getUint32(entry.valueOffsetPos, endian);
    if (offset < 0 || offset + entry.count * 8 > tiff.length) return null;
    final out = <double>[];
    for (int i = 0; i < entry.count; i++) {
      final num = bd.getUint32(offset + i * 8, endian);
      final den = bd.getUint32(offset + i * 8 + 4, endian);
      if (den == 0) return null;
      out.add(num / den);
    }
    return out;
  }

  static String _formatExposure(int num, int den) {
    final val = num / den;
    if (val >= 1.0) {
      return val == val.roundToDouble()
          ? '${val.toInt()} s'
          : '${val.toStringAsFixed(1)} s';
    }
    final inv = (den / num).round();
    return '1/$inv s';
  }

  static String? _formatExifDate(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    // Standard EXIF date: "YYYY:MM:DD HH:MM:SS"
    final m = RegExp(r'^(\d{4}):(\d{2}):(\d{2})\s+(\d{2}:\d{2})').firstMatch(raw);
    if (m != null) {
      return '${m.group(3)}.${m.group(2)}.${m.group(1)} ${m.group(4)}';
    }
    return raw;
  }

  // ---------------------------------------------------------------------------
  // Lossless JPEG Stripper
  // ---------------------------------------------------------------------------

  static Uint8List _stripJpeg(Uint8List bytes, ExifStripMode mode) {
    final out = BytesBuilder(copy: false);
    out.add(const [0xFF, 0xD8]); // SOI

    bool modified = false;
    int pos = 2;

    while (pos < bytes.length) {
      if (bytes[pos] != 0xFF) {
        out.add(Uint8List.sublistView(bytes, pos));
        break;
      }
      final markerStart = pos;
      while (pos < bytes.length && bytes[pos] == 0xFF) {
        pos++;
      }
      if (pos >= bytes.length) {
        out.add(Uint8List.sublistView(bytes, markerStart));
        break;
      }
      final marker = bytes[pos++];

      // Start of Scan (entropy-coded image data follows until EOI) — copy verbatim!
      if (marker == 0xDA) {
        out.add(Uint8List.sublistView(bytes, markerStart));
        break;
      }
      if (marker == 0xD9) {
        out.add(const [0xFF, 0xD9]);
        break;
      }
      if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
        out.add([0xFF, marker]);
        continue;
      }
      if (pos + 2 > bytes.length) {
        out.add(Uint8List.sublistView(bytes, markerStart));
        break;
      }
      final segLen = (bytes[pos] << 8) | bytes[pos + 1];
      if (segLen < 2 || pos + segLen > bytes.length) {
        out.add(Uint8List.sublistView(bytes, markerStart));
        break;
      }

      final segEnd = pos + segLen;
      final payloadStart = pos + 2;
      final payloadLen = segLen - 2;

      if (mode == ExifStripMode.all) {
        if (marker == 0xE1) {
          // APP1: EXIF or XMP
          if (payloadLen >= 6 && _matchesBytes(bytes, payloadStart, _exifHeader)) {
            modified = true;
            // Preserve non-normal EXIF Orientation so portrait phone shots don't rotate!
            final tiff = Uint8List.sublistView(bytes, payloadStart + 6, segEnd);
            final orientation = _parseTiff(tiff)?.orientation;
            if (orientation != null && orientation > 1 && orientation <= 8) {
              out.add(_buildMinimalOrientationApp1(orientation));
            }
            pos = segEnd;
            continue;
          }
          // XMP / Extended XMP APP1 -> strip
          modified = true;
          pos = segEnd;
          continue;
        }
        if (marker == 0xED || marker == 0xFE) {
          // APP13 (IPTC/Photoshop) or COM (Comment) -> strip
          modified = true;
          pos = segEnd;
          continue;
        }
      } else if (mode == ExifStripMode.gpsOnly) {
        if (marker == 0xE1 &&
            payloadLen >= 6 &&
            _matchesBytes(bytes, payloadStart, _exifHeader)) {
          final tiffCopy = Uint8List.fromList(bytes.sublist(payloadStart + 6, segEnd));
          if (_scrubGpsInTiff(tiffCopy)) {
            modified = true;
            final newSegLen = 2 + 6 + tiffCopy.length;
            out.add([0xFF, 0xE1, (newSegLen >> 8) & 0xFF, newSegLen & 0xFF]);
            out.add(_exifHeader);
            out.add(tiffCopy);
            pos = segEnd;
            continue;
          }
        } else if (marker == 0xE1 &&
            payloadLen >= _xmpHeader.length &&
            _matchesAscii(bytes, payloadStart, _xmpHeader)) {
          // Strip XMP only if it contains GPS tags
          final xmpText = String.fromCharCodes(bytes.sublist(payloadStart, segEnd));
          if (xmpText.contains('GPSLatitude') || xmpText.contains('GPSLongitude')) {
            modified = true;
            pos = segEnd;
            continue;
          }
        }
      }

      // Keep all other segments (APP0 JFIF, APP2 ICC profile, DQT, SOF, DHT, etc.) intact
      out.add([0xFF, marker]);
      out.add(Uint8List.sublistView(bytes, pos, segEnd));
      pos = segEnd;
    }

    return modified ? out.toBytes() : bytes;
  }

  /// Zeroes out the GPS IFD pointer (tag 0x8825) and wipes the GPS IFD entries
  /// in-place so camera EXIF stays intact while GPS coordinates are completely erased.
  static bool _scrubGpsInTiff(Uint8List tiff) {
    if (tiff.length < 8) return false;
    final Endian endian;
    if (tiff[0] == 0x49 && tiff[1] == 0x49) {
      endian = Endian.little;
    } else if (tiff[0] == 0x4D && tiff[1] == 0x4D) {
      endian = Endian.big;
    } else {
      return false;
    }
    final bd = ByteData.sublistView(tiff);
    if (bd.getUint16(2, endian) != 42) return false;
    final ifd0Offset = bd.getUint32(4, endian);
    final ifd0 = _readIfd(tiff, bd, ifd0Offset, endian);
    final gpsPtr = ifd0[0x8825];
    if (gpsPtr == null) return false;

    final gpsOffset = _readIntTag(bd, gpsPtr, endian);
    if (gpsOffset != null && gpsOffset > 0 && gpsOffset + 2 <= tiff.length) {
      final gpsIfd = _readIfd(tiff, bd, gpsOffset, endian);
      // Wipe out-of-line GPS rational/ASCII values first
      for (final e in gpsIfd.values) {
        final byteSize = _tiffTypeSize(e.type) * e.count;
        if (byteSize > 4) {
          final valOff = bd.getUint32(e.valueOffsetPos, endian);
          if (valOff >= 8 && valOff + byteSize <= tiff.length) {
            tiff.fillRange(valOff, valOff + byteSize, 0);
          }
        }
        tiff.fillRange(e.entryPos, e.entryPos + 12, 0);
      }
      // Set GPS IFD entry count to 0
      bd.setUint16(gpsOffset, 0, endian);
    }

    // Remove the 0x8825 entry from IFD0 by compacting subsequent IFD0 entries
    final totalCount = bd.getUint16(ifd0Offset, endian);
    final entriesStart = ifd0Offset + 2;
    final removeIdx = (gpsPtr.entryPos - entriesStart) ~/ 12;
    if (removeIdx >= 0 && removeIdx < totalCount) {
      for (int i = removeIdx; i < totalCount - 1; i++) {
        final dst = entriesStart + i * 12;
        final src = dst + 12;
        if (src + 12 <= tiff.length) {
          for (int k = 0; k < 12; k++) {
            tiff[dst + k] = tiff[src + k];
          }
        }
      }
      // Preserve next-IFD pointer right after compacted entries
      final oldNextIfdPos = entriesStart + totalCount * 12;
      final newNextIfdPos = entriesStart + (totalCount - 1) * 12;
      if (oldNextIfdPos + 4 <= tiff.length) {
        final nextIfd = bd.getUint32(oldNextIfdPos, endian);
        bd.setUint32(newNextIfdPos, nextIfd, endian);
        tiff.fillRange(newNextIfdPos + 4, oldNextIfdPos + 4, 0);
      }
      bd.setUint16(ifd0Offset, totalCount - 1, endian);
    } else {
      // Fallback: zero the GPS pointer value
      bd.setUint32(gpsPtr.valueOffsetPos, 0, endian);
    }
    return true;
  }

  /// Builds a minimal APP1 EXIF segment containing ONLY the TIFF Orientation tag (0x0112).
  static Uint8List _buildMinimalOrientationApp1(int orientation) {
    // TIFF payload: 8-byte header + 2-byte count + 12-byte entry + 4-byte nextIFD = 26 bytes
    final tiff = Uint8List(26);
    final bd = ByteData.sublistView(tiff);
    // Big-endian 'MM'
    tiff[0] = 0x4D;
    tiff[1] = 0x4D;
    bd.setUint16(2, 42, Endian.big);
    bd.setUint32(4, 8, Endian.big); // IFD0 at offset 8
    bd.setUint16(8, 1, Endian.big); // 1 entry
    bd.setUint16(10, 0x0112, Endian.big); // Orientation tag
    bd.setUint16(12, 3, Endian.big); // SHORT
    bd.setUint32(14, 1, Endian.big); // count = 1
    bd.setUint16(18, orientation, Endian.big);
    bd.setUint32(22, 0, Endian.big); // next IFD = 0

    final segLen = 2 + 6 + tiff.length;
    final out = BytesBuilder(copy: false);
    out.add([0xFF, 0xE1, (segLen >> 8) & 0xFF, segLen & 0xFF]);
    out.add(_exifHeader);
    out.add(tiff);
    return out.toBytes();
  }

  // ---------------------------------------------------------------------------
  // Lossless PNG Stripper
  // ---------------------------------------------------------------------------

  static Uint8List _stripPng(Uint8List bytes, ExifStripMode mode) {
    final out = BytesBuilder(copy: false);
    out.add(Uint8List.sublistView(bytes, 0, 8)); // PNG signature
    bool modified = false;
    int pos = 8;

    while (pos + 12 <= bytes.length) {
      final len = _readUint32BE(bytes, pos);
      final chunkEnd = pos + 12 + len;
      if (chunkEnd > bytes.length) {
        out.add(Uint8List.sublistView(bytes, pos));
        break;
      }
      final type = String.fromCharCodes(bytes.sublist(pos + 4, pos + 8));
      final isMetadataChunk =
          type == 'eXIf' || type == 'tEXt' || type == 'zTXt' || type == 'iTXt' || type == 'tIME';

      if (mode == ExifStripMode.all && isMetadataChunk) {
        modified = true;
        pos = chunkEnd;
        continue;
      }
      if (mode == ExifStripMode.gpsOnly && type == 'eXIf') {
        final tiffCopy = Uint8List.fromList(bytes.sublist(pos + 8, pos + 8 + len));
        if (_scrubGpsInTiff(tiffCopy)) {
          modified = true;
          final typeAndData = Uint8List(4 + tiffCopy.length);
          typeAndData.setRange(0, 4, bytes.sublist(pos + 4, pos + 8));
          typeAndData.setRange(4, typeAndData.length, tiffCopy);
          final crc = _crc32(typeAndData);
          final hdr = Uint8List(4);
          ByteData.sublistView(hdr).setUint32(0, tiffCopy.length, Endian.big);
          final crcBytes = Uint8List(4);
          ByteData.sublistView(crcBytes).setUint32(0, crc, Endian.big);
          out.add(hdr);
          out.add(typeAndData);
          out.add(crcBytes);
          pos = chunkEnd;
          continue;
        }
      }

      out.add(Uint8List.sublistView(bytes, pos, chunkEnd));
      pos = chunkEnd;
      if (type == 'IEND') break;
    }

    return modified ? out.toBytes() : bytes;
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  static int _tiffTypeSize(int type) => switch (type) {
        1 || 2 || 6 || 7 => 1,
        3 || 8 => 2,
        4 || 9 || 11 => 4,
        5 || 10 || 12 => 8,
        _ => 1,
      };

  static int _readUint32BE(Uint8List b, int offset) =>
      (b[offset] << 24) | (b[offset + 1] << 16) | (b[offset + 2] << 8) | b[offset + 3];

  static bool _matchesBytes(Uint8List haystack, int offset, List<int> needle) {
    if (offset + needle.length > haystack.length) return false;
    for (int i = 0; i < needle.length; i++) {
      if (haystack[offset + i] != needle[i]) return false;
    }
    return true;
  }

  static bool _matchesAscii(Uint8List haystack, int offset, String needle) {
    if (offset + needle.length > haystack.length) return false;
    for (int i = 0; i < needle.length; i++) {
      if (haystack[offset + i] != needle.codeUnitAt(i)) return false;
    }
    return true;
  }

  static int _crc32(Uint8List data) {
    var crc = 0xFFFFFFFF;
    for (final byte in data) {
      crc ^= byte;
      for (int i = 0; i < 8; i++) {
        if ((crc & 1) != 0) {
          crc = (crc >>> 1) ^ 0xEDB88320;
        } else {
          crc = crc >>> 1;
        }
      }
    }
    return (~crc) & 0xFFFFFFFF;
  }
}

class _IfdEntry {
  const _IfdEntry({
    required this.entryPos,
    required this.tag,
    required this.type,
    required this.count,
    required this.valueOffsetPos,
  });

  final int entryPos;
  final int tag;
  final int type;
  final int count;
  final int valueOffsetPos;
}
