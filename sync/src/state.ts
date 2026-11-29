import { withSession, toNumber } from './db.ts';
import { GET_STATE } from './cypher.ts';

export interface SyncState {
  lastSeq: number | null;
  bootstrappedAt: unknown;
}

export async function getSyncState(): Promise<SyncState | null> {
  return withSession(async (session) => {
    const result = await session.run(GET_STATE);
    const record = result.records[0];
    if (!record) return null;
    return {
      lastSeq: toNumber(record.get('last_seq')),
      bootstrappedAt: record.get('bootstrapped_at'),
    };
  });
}
