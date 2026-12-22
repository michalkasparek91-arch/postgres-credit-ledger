-- Credit wallet with an append-only ledger and an atomic, server-priced spend.
-- Standalone, simplified reimplementation of a pattern I use in production
-- (Supabase / PostgreSQL). Runs on plain PostgreSQL 15+.

-- Roles: in Supabase these exist already; here we create them for the demo.
do $$ begin
  if not exists (select 1 from pg_roles where rolname = 'app_user') then
    create role app_user nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'app_admin') then
    create role app_admin nologin;
  end if;
end $$;

create schema if not exists app;
grant usage on schema app to app_user, app_admin;

-- Who is calling. Supabase would use auth.uid(); here a session setting.
create or replace function app.current_user_id() returns uuid
language sql stable as $$
  select nullif(current_setting('app.user_id', true), '')::uuid
$$;

-- One wallet per user. The balance is a cache of the ledger, never written by clients.
create table app.wallets (
  user_id    uuid primary key,
  balance    integer not null default 0 check (balance >= 0),
  updated_at timestamptz not null default now()
);

-- Prices live on the server. Clients send *what* they buy, never *how much* it costs.
create table app.categories (
  id          text primary key,
  offer_price integer not null check (offer_price > 0)
);

create table app.offers (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references app.wallets(user_id),
  category_id text not null references app.categories(id),
  created_at  timestamptz not null default now()
);

-- The single source of truth. Every change of balance is one row here.
create table app.credit_transactions (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references app.wallets(user_id),
  amount      integer not null check (amount <> 0),   -- + grant / refund, - spend
  reason      text not null check (reason in ('grant', 'offer', 'refund')),
  offer_id    bigint references app.offers(id),
  created_at  timestamptz not null default now()
);
create index on app.credit_transactions (user_id, created_at);

-- Append-only: no UPDATE or DELETE, for anyone, ever. Corrections are new rows.
create or replace function app.forbid_ledger_change() returns trigger
language plpgsql as $$
begin
  raise exception 'credit_transactions is append-only (% is not allowed)', tg_op;
end $$;

create trigger credit_transactions_append_only
  before update or delete on app.credit_transactions
  for each row execute function app.forbid_ledger_change();

-- Row level security: users read only their own rows and write nothing directly.
alter table app.wallets enable row level security;
alter table app.credit_transactions enable row level security;
alter table app.offers enable row level security;

create policy wallets_read_own on app.wallets
  for select to app_user using (user_id = app.current_user_id());
create policy ledger_read_own on app.credit_transactions
  for select to app_user using (user_id = app.current_user_id());
create policy offers_read_own on app.offers
  for select to app_user using (user_id = app.current_user_id());

create policy admin_all_wallets on app.wallets for all to app_admin using (true) with check (true);
create policy admin_all_ledger on app.credit_transactions for select to app_admin using (true);

grant select on app.wallets, app.credit_transactions, app.offers, app.categories to app_user, app_admin;
-- Note what is NOT granted: no INSERT/UPDATE/DELETE on wallets or the ledger for app_user.

-- Internal helper: the only code path that changes a balance.
-- It writes the ledger row and the cached balance in the same transaction.
create or replace function app._post(p_user uuid, p_amount integer, p_reason text, p_offer bigint)
returns integer
language plpgsql security definer set search_path = app, pg_temp as $$
declare
  v_balance integer;
begin
  -- Row lock: concurrent spends for the same user queue up here instead of racing.
  select balance into v_balance from app.wallets where user_id = p_user for update;
  if not found then
    raise exception 'wallet not found';
  end if;
  if v_balance + p_amount < 0 then
    raise exception 'insufficient credits: balance %, needed %', v_balance, -p_amount
      using errcode = 'P0001';
  end if;

  insert into app.credit_transactions (user_id, amount, reason, offer_id)
  values (p_user, p_amount, p_reason, p_offer);

  update app.wallets set balance = v_balance + p_amount, updated_at = now()
  where user_id = p_user;

  return v_balance + p_amount;
end $$;
revoke all on function app._post(uuid, integer, text, bigint) from public;

-- Admin only: grant credits (e.g. after a payment webhook).
create or replace function app.grant_credits(p_user uuid, p_amount integer)
returns integer
language plpgsql security definer set search_path = app, pg_temp as $$
begin
  -- Who may call this is decided by EXECUTE privileges below (app_admin only).
  if p_amount <= 0 then
    raise exception 'grant must be positive';
  end if;
  insert into app.wallets (user_id) values (p_user) on conflict do nothing;
  return app._post(p_user, p_amount, 'grant', null);
end $$;
revoke all on function app.grant_credits(uuid, integer) from public;
grant execute on function app.grant_credits(uuid, integer) to app_admin;

-- User action: submit an offer. One transaction: price lookup, lock, debit, offer row.
-- If anything fails, nothing is written. No client-side refunds needed.
create or replace function app.submit_offer(p_category text)
returns bigint
language plpgsql security definer set search_path = app, pg_temp as $$
declare
  v_user  uuid := app.current_user_id();
  v_price integer;
  v_offer bigint;
begin
  if v_user is null then
    raise exception 'not signed in' using errcode = '42501';
  end if;

  select offer_price into v_price from app.categories where id = p_category;
  if not found then
    raise exception 'unknown category %', p_category;
  end if;

  insert into app.offers (user_id, category_id) values (v_user, p_category)
  returning id into v_offer;

  perform app._post(v_user, -v_price, 'offer', v_offer);   -- raises => whole call rolls back
  return v_offer;
end $$;
revoke all on function app.submit_offer(text) from public;
grant execute on function app.submit_offer(text) to app_user;

-- Admin only: refund an offer with a compensating entry (never by editing history).
create or replace function app.refund_offer(p_offer bigint)
returns integer
language plpgsql security definer set search_path = app, pg_temp as $$
declare
  v_user uuid;
  v_paid integer;
begin
  select user_id, -sum(amount) into v_user, v_paid
  from app.credit_transactions where offer_id = p_offer group by user_id;
  if v_user is null or v_paid <= 0 then
    raise exception 'nothing to refund for offer %', p_offer;
  end if;
  return app._post(v_user, v_paid, 'refund', p_offer);
end $$;
revoke all on function app.refund_offer(bigint) from public;
grant execute on function app.refund_offer(bigint) to app_admin;

-- Health check: the cached balance must always equal the sum of the ledger.
create or replace view app.wallet_drift as
select w.user_id, w.balance, coalesce(sum(t.amount), 0) as ledger_sum
from app.wallets w
left join app.credit_transactions t on t.user_id = w.user_id
group by w.user_id, w.balance
having w.balance <> coalesce(sum(t.amount), 0);
