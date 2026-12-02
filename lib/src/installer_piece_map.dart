/// SHA-256 digests of consecutive, fixed-size pieces of the target APK.
/// Only the final piece can be shorter than [pieceLength].
class InstallerPieceMap {
  InstallerPieceMap({
    required this.size,
    required this.pieceLength,
    required List<String> hashes,
  }) : hashes = List.unmodifiable(hashes.map((hash) => hash.toLowerCase())) {
    if (size <= 0 ||
        pieceLength <= 0 ||
        hashes.length != 1 + (size - 1) ~/ pieceLength) {
      throw ArgumentError(
        'Piece count must match the target APK size and piece length.',
      );
    }
    if (!this.hashes.every(isSha256Checksum)) {
      throw ArgumentError('Each piece must have a SHA-256 digest.');
    }
  }

  /// Size of the complete target APK in bytes.
  final int size;

  /// Number of bytes per piece, except for the final piece.
  final int pieceLength;

  /// Lowercase hexadecimal digests in target file order.
  final List<String> hashes;
}

final _sha256Hex = RegExp(r'^[0-9a-fA-F]{64}$');

/// Whether [value] is a 64-character hexadecimal SHA-256 digest.
bool isSha256Checksum(Object? value) =>
    value is String && _sha256Hex.hasMatch(value);
