-- Snapshot the displayed registration once. An omitted key from a previous
-- app version must not undo a trip-specific correction or follow settings.
lock table public.ledger_states in share row exclusive mode;
create table private.ledger_trip_vehicle_backup (
  organization_id uuid primary key,
  revision bigint not null,
  document jsonb not null,
  backed_up_at timestamptz not null default now()
);
alter table private.ledger_trip_vehicle_backup enable row level security;
revoke all on private.ledger_trip_vehicle_backup from public, anon, authenticated;
insert into private.ledger_trip_vehicle_backup (organization_id, revision, document)
select organization_id, revision, document from public.ledger_states;

create function private.save_trip_vehicle()
returns trigger language plpgsql set search_path = '' as $$
declare
  previous jsonb := '{}'::jsonb;
  vehicles jsonb;
  items jsonb;
begin
  if tg_op = 'UPDATE' then previous := old.document; end if;
  if exists (
    select from jsonb_array_elements(new.document->'trips') t
    where t ? 'vehicle' and (jsonb_typeof(t->'vehicle') <> 'string' or length(t->>'vehicle') > 40)
  ) then raise exception 'invalid_trip_vehicle' using errcode = 'P0001'; end if;

  if not exists (select from jsonb_array_elements(new.document->'trips') t where not (t ? 'vehicle'))
    then return new; end if;

  select jsonb_object_agg(t->>'id', coalesce(t->>'vehicle', previous#>>'{settings,vehicle}', ''))
  into vehicles from jsonb_array_elements(previous->'trips') t;
  select jsonb_agg(case when t.item ? 'vehicle' then t.item else
    t.item || jsonb_build_object('vehicle', coalesce(vehicles->>(t.item->>'id'), new.document#>>'{settings,vehicle}', ''))
    end order by t.pos)
  into items from jsonb_array_elements(new.document->'trips') with ordinality t(item,pos);
  new.document := jsonb_set(new.document, '{trips}', items);
  return new;
end;
$$;
revoke all on function private.save_trip_vehicle() from public, anon, authenticated;
create trigger save_trip_vehicle before insert or update of document on public.ledger_states
for each row execute function private.save_trip_vehicle();

-- Only touch ledgers with missing registrations. Both triggers run on update.
update public.ledger_states set document = document, revision = revision + 1, updated_at = now()
where exists (select from jsonb_array_elements(document->'trips') t where not (t ? 'vehicle'));

-- Abort if anything else changed, including the order of records or frozen prices.
do $$
begin
  if exists (
    select from public.ledger_states s join private.ledger_trip_vehicle_backup b using (organization_id)
    where s.document is distinct from jsonb_set(b.document, '{trips}', coalesce((
      select jsonb_agg(jsonb_build_object('vehicle', coalesce(b.document#>>'{settings,vehicle}', '')) || t.item order by t.pos)
      from jsonb_array_elements(b.document->'trips') with ordinality t(item,pos)
    ), '[]'::jsonb))
  ) then raise exception 'trip_vehicle_migration_mismatch'; end if;
end $$;
