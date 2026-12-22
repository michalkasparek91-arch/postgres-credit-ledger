import { PGlite } from '@electric-sql/pglite';
import { readFileSync } from 'node:fs';
import { beforeEach, describe, expect, it } from 'vitest';

const schema = readFileSync(new URL('../sql/schema.sql', import.meta.url), 'utf8');

const ALICE = '00000000-0000-0000-0000-00000000000a';
const BOB = '00000000-0000-0000-0000-00000000000b';

let db: PGlite;

async function asAdmin<T>(fn: () => Promise<T>): Promise<T> {
  await db.exec(`set role app_admin`);
  try { return await fn(); } finally { await db.exec(`reset role`); }
}

async function asUser<T>(userId: string, fn: () => Promise<T>): Promise<T> {
  await db.exec(`set role app_user; select set_config('app.user_id', '${userId}', false);`);
  try { return await fn(); } finally { await db.exec(`reset role; select set_config('app.user_id', '', false);`); }
}

async function balance(userId: string) {
  const r = await db.query<{ balance: number }>(`select balance from app.wallets where user_id = $1`, [userId]);
  return r.rows[0]?.balance;
}

beforeEach(async () => {
  db = new PGlite();
  await db.exec(schema);
  await db.exec(`insert into app.categories values ('plumbing', 30), ('cleaning', 10)`);
  await asAdmin(() => db.query(`select app.grant_credits($1, 50)`, [ALICE]));
});

describe('credit wallet', () => {
  it('charges the server-side price and records one ledger row', async () => {
    await asUser(ALICE, () => db.query(`select app.submit_offer('plumbing')`));
    expect(await balance(ALICE)).toBe(20);

    const rows = await db.query(`select amount, reason from app.credit_transactions where user_id = $1 order by id`, [ALICE]);
    expect(rows.rows).toEqual([
      { amount: 50, reason: 'grant' },
      { amount: -30, reason: 'offer' },
    ]);
  });

  it('rolls back the whole offer when credits are insufficient', async () => {
    await asUser(ALICE, () => db.query(`select app.submit_offer('plumbing')`)); // 50 -> 20
    await expect(
      asUser(ALICE, () => db.query(`select app.submit_offer('plumbing')`)),
    ).rejects.toThrow(/insufficient credits/);

    expect(await balance(ALICE)).toBe(20);
    const offers = await db.query(`select count(*)::int as n from app.offers where user_id = $1`, [ALICE]);
    expect(offers.rows[0]).toEqual({ n: 1 }); // the failed offer left no trace
  });

  it('does not let a signed-in user mint credits', async () => {
    await expect(
      asUser(ALICE, () => db.query(`select app.grant_credits($1, 1000)`, [ALICE])),
    ).rejects.toThrow(/permission denied/);
    await expect(
      asUser(ALICE, () => db.query(`insert into app.credit_transactions (user_id, amount, reason) values ($1, 1000, 'grant')`, [ALICE])),
    ).rejects.toThrow(/permission denied/);
    await expect(
      asUser(ALICE, () => db.query(`update app.wallets set balance = 1000 where user_id = $1`, [ALICE])),
    ).rejects.toThrow(/permission denied/);
    expect(await balance(ALICE)).toBe(50);
  });

  it('keeps the ledger append-only, even for the table owner', async () => {
    await expect(db.query(`update app.credit_transactions set amount = 999`)).rejects.toThrow(/append-only/);
    await expect(db.query(`delete from app.credit_transactions`)).rejects.toThrow(/append-only/);
  });

  it('refunds with a compensating entry instead of editing history', async () => {
    const r = await asUser(ALICE, () => db.query<{ submit_offer: number }>(`select app.submit_offer('cleaning')`));
    const offerId = r.rows[0].submit_offer;
    await asAdmin(() => db.query(`select app.refund_offer($1)`, [offerId]));

    expect(await balance(ALICE)).toBe(50);
    const rows = await db.query(`select amount, reason from app.credit_transactions where offer_id = $1 order by id`, [offerId]);
    expect(rows.rows).toEqual([
      { amount: -10, reason: 'offer' },
      { amount: 10, reason: 'refund' },
    ]);
  });

  it('shows users only their own wallet and ledger (RLS)', async () => {
    await asAdmin(() => db.query(`select app.grant_credits($1, 5)`, [BOB]));
    const seen = await asUser(BOB, () => db.query(`select user_id from app.credit_transactions`));
    expect(seen.rows.every((row: any) => row.user_id === BOB)).toBe(true);
    const wallets = await asUser(BOB, () => db.query(`select user_id from app.wallets`));
    expect(wallets.rows).toEqual([{ user_id: BOB }]);
  });

  it('never drifts: cached balance always equals the ledger sum', async () => {
    await asUser(ALICE, () => db.query(`select app.submit_offer('cleaning')`));
    await asUser(ALICE, () => db.query(`select app.submit_offer('cleaning')`));
    await asUser(ALICE, () => db.query(`select app.submit_offer('plumbing')`)); // 30 left -> exactly enough
    await expect(asUser(ALICE, () => db.query(`select app.submit_offer('cleaning')`))).rejects.toThrow(/insufficient/);
    expect(await balance(ALICE)).toBe(0);
    const drift = await db.query(`select * from app.wallet_drift`);
    expect(drift.rows).toEqual([]);
  });
});
