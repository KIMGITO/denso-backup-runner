-- Run once in the Supabase SQL editor (as postgres). Makes the read-only login the backup runner uses.
-- Replace CHANGE_ME with a long random password (openssl rand -base64 32) and keep it in the password
-- manager. The session pooler user name for it is: backup_reader.<project-ref>
--
-- BYPASSRLS is needed so the dump sees every row; pg_read_all_data gives read access to everything.
-- The login cannot write, create or change anything.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'backup_reader') then
    create role backup_reader login password 'CHANGE_ME' bypassrls;
  else
    alter role backup_reader with login password 'CHANGE_ME' bypassrls;
  end if;
end $$;
grant pg_read_all_data to backup_reader;
grant usage on schema cron to backup_reader;
grant select on cron.job to backup_reader;
alter role backup_reader set statement_timeout = '30min';
alter role backup_reader set default_transaction_read_only = on;
