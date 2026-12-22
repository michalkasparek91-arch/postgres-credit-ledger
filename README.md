# postgres-credit-ledger

A small, self-contained example of a **credit wallet done safely in PostgreSQL**: an append-only ledger, a server-priced and atomic "spend" function, row level security, and tests that prove the rules hold.

It's a simplified, standalone rewrite of a pattern I use in production on [Zrobee](https://zrobee.cz), a two-sided services marketplace (Supabase / PostgreSQL) where professionals spend credits to send offers to customers. The production code is private; this repo shows the idea without any business data.

## The problem it solves

An audit of our original credit system found three issues that are common in early-stage apps:

1. **Two sources of truth.** The balance was stored in more than one place, and they could drift apart.
2. **Clients could change balances.** A database function meant for internal use was callable by any signed-in user, so in theory someone could mint their own credits.
3. **Client-side money logic.** The app charged credits and then, if creating the offer failed, tried to refund from the client. If the refund also failed, the user could lose credits.

## The design

| Rule | How it's enforced |
| --- | --- |
| One source of truth | Every change is a row in `credit_transactions`. `wallets.balance` is only a cache, written in the same transaction, and the `wallet_drift` view must always be empty. |
| History is never edited | A trigger rejects every `UPDATE` and `DELETE` on the ledger, even from the table owner. Refunds are new, compensating rows. |
| Users can't mint credits | Users get `SELECT` only. Granting credits is a `SECURITY DEFINER` function executable only by an admin role. RLS limits users to their own rows. |
| Prices come from the server | `submit_offer(category)` looks up the price itself. The client says *what* it buys, never *how much* it costs. |
| All or nothing | `submit_offer` locks the wallet row (`FOR UPDATE`), creates the offer and debits the ledger in one transaction. If credits are insufficient, nothing is written. No client-side refunds. |
| No race conditions | The row lock makes concurrent spends for the same user wait for each other instead of double-spending. |

Everything lives in [`sql/schema.sql`](sql/schema.sql) (about 180 lines, commented).

## Tests

The tests run real PostgreSQL in-process via [PGlite](https://github.com/electric-sql/pglite), so there's nothing to install besides Node.

```bash
npm install
npm test
```

They check that:

- an offer charges the server-side price and writes exactly one ledger row;
- a failed offer (not enough credits) leaves no offer and no ledger row behind;
- a signed-in user can't mint credits by calling the grant function, inserting into the ledger or updating the balance;
- the ledger is append-only, even for the table owner;
- a refund is a compensating entry, not an edit;
- users only see their own wallet and ledger rows (RLS);
- the cached balance always equals the sum of the ledger.

## What's deliberately left out

To keep it readable, this example skips things a production system also needs: idempotency keys for payment webhooks, a payments table linked to grants, audit of admin actions, and concurrency tests with multiple connections (PGlite runs a single connection). In production, roles map to Supabase's `authenticated` / `service_role` and the user id comes from `auth.uid()`.

## License

MIT
