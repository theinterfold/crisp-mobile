// SPDX-License-Identifier: LGPL-3.0-only
import { parseAbi } from 'viem'

/** The part of the poll board (`CrispSignalAztec`) the app reads. */
export const boardAbi = parseAbi([
  'function CRISP_PROGRAM() view returns (address)',
  'function pollCount() view returns (uint256)',
  'struct BoardPoll { uint256 e3Id; address creator; address feeToken; uint64 createdAt; string metadataCid; }',
  'function getPoll(uint256 pollId) view returns (BoardPoll)',
  'function getPolls(uint256 before, uint256 count) view returns (uint256[] ids, BoardPoll[] page)',
])

export const interfoldAbi = parseAbi([
  'struct E3 { uint256 seed; uint8 committeeSize; uint256 requestBlock; uint256[2] inputWindow; bytes32 encryptionSchemeId; address e3Program; uint8 paramSet; bytes customParams; address decryptionVerifier; address pkVerifier; bytes32 committeePublicKey; bytes32 ciphertextOutput; bytes plaintextOutput; address requester; bytes32 ciphertextCommitment; }',
  'function getE3(uint256 e3Id) view returns (E3)',
  'function getE3Stage(uint256 e3Id) view returns (uint8)',
])

/** The part of `CRISPAztecProgram` (and its `CRISPRemoteProgram` base) the app reads. */
export const crispAztecProgramAbi = parseAbi([
  'function interfold() view returns (address)',
  'function l2Program() view returns (bytes32)',
  'function scopeOf(uint256 e3Id) view returns (string)',
  'function decodeTally(uint256 e3Id) view returns (uint256[] votes)',
  'struct Round { bytes32 paramsHash; uint256 numOptions; uint256 inputLimit; bool keyRelayed; bool rootSubmitted; uint256 inputRoot; uint256 numInputs; }',
  'function getRound(uint256 e3Id) view returns (Round)',
])

/** Mirrors `IInterfold.E3Stage`. */
export const E3_STAGES = ['None', 'Requested', 'CommitteeFinalized', 'KeyPublished', 'CiphertextReady', 'Complete', 'Failed'] as const
