-- Ejecutar una vez en SQL Editor del proyecto elegido. No modifica tablas ajenas.
begin;
create table if not exists public.mp_tenders (
  code text primary key check (code ~ '^[A-Za-z0-9-]+$'),
  title text not null,
  first_seen_at timestamptz not null default now(),
  detail_fetched_at timestamptz,
  last_detail_attempt_at timestamptz,
  buyer_name text,
  buyer_rut text,
  publication_date text,
  closing_date text,
  status text,
  description text,
  url text,
  is_agency boolean not null default false,
  matched boolean not null default false,
  themes jsonb not null default '[]'::jsonb,
  raw_detail jsonb,
  ntfy_sent_at timestamptz,
  email_sent_at timestamptz
);
create table if not exists public.mp_state (
  key text primary key,
  value jsonb not null
);
create index if not exists mp_tenders_pending_details
  on public.mp_tenders (last_detail_attempt_at, first_seen_at, code)
  where detail_fetched_at is null;
create index if not exists mp_tenders_pending_alerts
  on public.mp_tenders (first_seen_at, code) where matched;
alter table public.mp_tenders enable row level security;
alter table public.mp_state enable row level security;
-- Tablas privadas: solo el job con clave backend puede usarlas.
revoke all on public.mp_tenders, public.mp_state from public, anon, authenticated;
grant usage on schema public to service_role;
grant select, insert, update on public.mp_tenders, public.mp_state to service_role;
commit;

-- Verificación posterior:
select relname, relrowsecurity from pg_class
where oid in ('public.mp_tenders'::regclass, 'public.mp_state'::regclass);
