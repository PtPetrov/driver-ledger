-- Run inside a rolled-back transaction. Exercise both production triggers.
create temporary table vehicle_fixture (document jsonb);
create trigger enforce_ledger_rate_snapshots before insert or update of document on vehicle_fixture
  for each row execute function private.enforce_ledger_rate_snapshots();
create trigger save_trip_vehicle before insert or update of document on vehicle_fixture
  for each row execute function private.save_trip_vehicle();
do $$
declare
  doc jsonb;
  original jsonb;
begin
  doc := jsonb_set(private.default_ledger_document(), '{settings,vehicle}', '"FIRST"')
    || '{"version":11, "trips":[{"id":"a","number":"1","totalKilometers":100,"restDays":1}]}'::jsonb;
  insert into vehicle_fixture values (doc) returning document into original;
  assert original#>>'{trips,0,vehicle}' is not distinct from 'FIRST';

  -- Simulate a previous client omitting plates and sending trips in reverse order.
  doc := jsonb_set(original, '{settings,vehicle}', '"SECOND"');
  doc := jsonb_set(doc, '{trips}', jsonb_build_array('{"id":"b","number":"2"}'::jsonb, (original#>'{trips,0}') - 'vehicle'));
  update vehicle_fixture set document=doc returning document into doc;
  assert doc#>>'{trips,0,vehicle}' is not distinct from 'SECOND';
  assert doc#>'{trips,1}' is not distinct from original#>'{trips,0}';

  update vehicle_fixture set document=jsonb_set(document,'{trips,1,vehicle}','"CORRECTED"') returning document into doc;
  assert doc#>>'{settings,vehicle}' is not distinct from 'SECOND';
  assert doc#>>'{trips,0,vehicle}' is not distinct from 'SECOND';
  assert doc#>>'{trips,1,vehicle}' is not distinct from 'CORRECTED';
  assert doc#>'{trips,1,pricing}' is not distinct from original#>'{trips,0,pricing}';

  update vehicle_fixture set document=jsonb_set(document #- '{trips,1,vehicle}', '{settings,vehicle}', '"THIRD"') returning document into doc;
  assert doc#>>'{trips,1,vehicle}' is not distinct from 'CORRECTED';
  assert doc#>>'{trips,0,vehicle}' is not distinct from 'SECOND';
  begin
    update vehicle_fixture set document=jsonb_set(document,'{trips,0,vehicle}',to_jsonb(repeat('x',41)));
    raise exception 'expected invalid registration length';
  exception when sqlstate 'P0001' then
    if sqlerrm <> 'invalid_trip_vehicle' then raise; end if;
  end;
end $$;
