import 'dart:typed_data';

import 'package:app/src/aztec/slot_head.dart';
import 'package:flutter_test/flutter_test.dart';

/// An entry whose ciphertext is the single byte [tag]; its logged commitment is [commit] ("good" bytes commit to their tag).
SlotEntry entry(int index, int parentPlusOne, int tag, {int? commit}) =>
    SlotEntry(index: index, parentIndexPlusOne: parentPlusOne, encryptedVoteHash: '0x$tag', ctCommitment: '0x${(commit ?? tag).toRadixString(16)}');

Future<Uint8List?> bytes(SlotEntry e) async => Uint8List.fromList([int.parse(e.encryptedVoteHash.substring(2))]);
Future<String> commitment(Uint8List b) async => '0x${b.first.toRadixString(16)}';

void main() {
  test('the head is the latest entry whose bytes re-commit to the logged commitment', () async {
    final state = await resolveSlotState([entry(0, 0, 10), entry(1, 1, 11)], bytesOf: bytes, commitmentOf: commitment);
    expect(state.head?.index, 1);
    expect(state.head?.ciphertext, [11]);
    expect(state.lastSeenPlusOne, 2);
  });

  test('a poisoned latest entry is skipped: the next vote names the last usable one, and the guard still covers the poison', () async {
    // Entry 1 names entry 0 as its parent but its bytes do not reproduce the logged commitment (a poisoned mask).
    final entries = [entry(0, 0, 10), entry(1, 1, 11, commit: 99)];
    final state = await resolveSlotState(entries, bytesOf: bytes, commitmentOf: commitment);
    expect(state.head?.index, 0);
    expect(state.lastSeenPlusOne, 2, reason: 'cast is guarded by the latest committed entry, usable or not');
  });

  test('an entry that builds on a poisoned one does not count either', () async {
    final entries = [entry(0, 0, 10), entry(1, 1, 11, commit: 99), entry(2, 2, 12)];
    final state = await resolveSlotState(entries, bytesOf: bytes, commitmentOf: commitment);
    expect(state.head?.index, 0);
    expect(state.lastSeenPlusOne, 3);
  });

  test('bytes that cannot be decoded count as an unusable entry, not an error', () async {
    final state = await resolveSlotState(
      [entry(0, 0, 10), entry(1, 1, 11)],
      bytesOf: bytes,
      commitmentOf: (b) async => b.first == 11 ? throw StateError('not a ciphertext') : commitment(b),
    );
    expect(state.head?.index, 0);
    expect(state.lastSeenPlusOne, 2);
  });

  test('a slot with no usable entry has no head', () async {
    final state = await resolveSlotState([entry(0, 0, 10, commit: 99)], bytesOf: bytes, commitmentOf: commitment);
    expect(state.head, isNull);
    expect(state.lastSeenPlusOne, 1);
    final empty = await resolveSlotState([], bytesOf: bytes, commitmentOf: commitment);
    expect(empty.head, isNull);
    expect(empty.lastSeenPlusOne, 0);
  });

  test('entries whose bytes no source has leave the head open instead of guessing', () async {
    await expectLater(
      resolveSlotState([entry(0, 0, 10), entry(1, 1, 11)], bytesOf: (e) async => e.index == 1 ? null : bytes(e), commitmentOf: commitment),
      throwsA(isA<SlotHeadUnavailable>().having((e) => e.entry.index, 'entry', 1)),
    );
  });

  test('what became of a sent input', () {
    final entries = [entry(0, 0, 10), entry(1, 1, 11, commit: 99), entry(2, 1, 12)];
    HeadStatus of(int tag, int parent, int? head) => selectionOf(entries, head, encryptedVoteHash: '0x$tag', parentIndexPlusOne: parent);
    expect(of(12, 1, 2), HeadStatus.head);
    expect(of(10, 0, 2), HeadStatus.superseded);
    expect(of(11, 1, 2), HeadStatus.dropped, reason: 'committed but not on the head chain');
    expect(of(99, 0, 2), HeadStatus.unseen);
  });
}
