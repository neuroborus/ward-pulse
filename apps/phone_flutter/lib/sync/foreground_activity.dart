/// An Activity-owned operation, checked again by native storage at commit.
final class ForegroundActivityProof {
  const ForegroundActivityProof(this.ticket, this.isCurrent);

  final String ticket;
  final Future<bool> Function() isCurrent;

  Future<void> confirm() async {
    if (!await isCurrent()) throw const ForegroundActivityRetired();
  }
}

final class ForegroundActivityRetired implements Exception {
  const ForegroundActivityRetired();
}
