select vault.create_secret(encode(extensions.gen_random_bytes(32),'hex'),'pd-complaint-poll');
select cron.schedule('pd-complaint-notices','*/15 * * * *', $poll$
  select net.http_post(
    url:='https://pbwgvyhchpzmgqjyqxzv.supabase.co/functions/v1/complaint-notices',
    headers:=jsonb_build_object('Content-Type','application/json','x-complaint-poll-key',decrypted_secret),
    body:='{}'::jsonb,timeout_milliseconds:=90000)
  from vault.decrypted_secrets where name='pd-complaint-poll';
$poll$);
