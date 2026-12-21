-- 014: course content section (owner's update list, item 5).
-- Run once, after 013. It adds to the database and changes no learner, submission, mark, register or review.
--
-- What it adds:
--   * A PRIVATE storage bucket, 'course-content', for the files (PDF, Word, PowerPoint; up to 50 MB each).
--     The files are never public: each download uses a link that is created for the signed-in person and soon expires.
--   * fc_materials: the list of files per session. Each is for 'learners' or for 'staff' (teachers and the admin only).
--   * fc_sessions.content_open: whether a session's learner files are open to the class. Everything starts closed.
--   * fc_content(): the Course content page. fc_content_write(): the admin adds and removes files; any teacher or the
--     admin opens and closes a session's content.
--   * The lock (owner's decision, 21 Dec 2026): a learner can see and download a session's files only once a teacher has
--     marked them present, late or excused at a meeting of that session (a catch-up meeting counts). Absent, or not
--     marked yet, means locked. The rule lives in one place, fc_private.content_state.
begin;

alter table public.fc_sessions add column if not exists content_open boolean not null default false;
create table if not exists public.fc_materials (
 id uuid primary key default gen_random_uuid(), session_id text not null references public.fc_sessions(id),
 title text not null check(length(title) between 1 and 150), audience text not null check(audience in ('learners','staff')),
 path text not null unique, filename text not null, bytes bigint not null, added_by text not null, added_at timestamptz not null default now()
);
create index if not exists fc_materials_session on public.fc_materials(session_id);
alter table public.fc_materials enable row level security;
revoke all on public.fc_materials from public,anon,authenticated;

insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types) values('course-content','course-content',false,52428800,array[
 'application/pdf','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document',
 'application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation'])
on conflict(id) do update set public=false,file_size_limit=excluded.file_size_limit,allowed_mime_types=excluded.allowed_mime_types;

-- 'closed' (not opened to the class yet), 'absent' (this learner missed the session), 'unmarked' (not on the register yet) or 'open'.
create or replace function fc_private.content_state(p_session text,p_learner text) returns text language sql stable security definer set search_path='' as $$
 select case when not coalesce((select content_open from public.fc_sessions where id=p_session),false) then 'closed'
  when coalesce(bool_or(st in ('present','late','excused')),false) then 'open'
  when coalesce(bool_or(st='absent'),false) then 'absent' else 'unmarked' end
 from (select data->p_learner->>'status' st from public.fc_attendance where session_id=p_session) a
$$;

-- Storage asks these two before any file is read, uploaded or removed. They answer false, never an error, so they
-- cannot disturb other buckets.
create or replace function public.fc_can_read_file(p_path text) returns boolean language sql stable security definer set search_path='' as $$
 select coalesce((select fc_private.is_staff(m.role) or exists(select 1 from public.fc_materials f where f.path=p_path and f.audience='learners' and fc_private.content_state(f.session_id,m.email)='open')
  from public.fc_members m where m.email=fc_private.email() and m.active),false)
$$;
create or replace function public.fc_can_manage_files() returns boolean language sql stable security definer set search_path='' as $$
 select exists(select 1 from public.fc_members where email=fc_private.email() and active and role='admin')
$$;
drop policy if exists "course content read" on storage.objects;
drop policy if exists "course content upload" on storage.objects;
drop policy if exists "course content remove" on storage.objects;
create policy "course content read" on storage.objects for select to authenticated using (bucket_id='course-content' and public.fc_can_read_file(name));
create policy "course content upload" on storage.objects for insert to authenticated with check (bucket_id='course-content' and public.fc_can_manage_files());
create policy "course content remove" on storage.objects for delete to authenticated using (bucket_id='course-content' and public.fc_can_manage_files());

-- Every session with its files. A learner gets file names only for sessions that are open to them.
create or replace function public.fc_content() returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); staff boolean:=fc_private.is_staff(m.role);
begin
 return (select coalesce(jsonb_agg(jsonb_build_object('session',s.id,'title',s.content->>'title','open',s.content_open,
   'state',case when staff then null else x.state end,
   'files',case when staff or x.state='open' then (select coalesce(jsonb_agg(jsonb_build_object('id',f.id,'title',f.title,'path',f.path,'filename',f.filename,'bytes',f.bytes)
      ||case when staff then jsonb_build_object('audience',f.audience,'addedAt',f.added_at) else '{}'::jsonb end order by f.audience,f.added_at,f.title),'[]')
     from public.fc_materials f where f.session_id=s.id and (staff or f.audience='learners')) else '[]'::jsonb end) order by s.id),'[]')
  from public.fc_sessions s cross join lateral (select case when staff then 'open' else fc_private.content_state(s.id,m.email) end state) x);
end $$;

create or replace function public.fc_content_write(p_action text,p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); sid text; ttl text; aud text; pth text; fname text; size bigint;
begin
 if not fc_private.is_staff(m.role) then raise exception 'Teacher or admin access required' using errcode='42501';end if;
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>5000 then raise exception 'Invalid request';end if;
 if p_action='open' then
  sid:=p_data->>'session';
  if jsonb_typeof(p_data->'open') is distinct from 'boolean' then raise exception 'Invalid request';end if;
  update public.fc_sessions set content_open=(p_data->>'open')::boolean where id=sid;
  if not found then raise exception 'Unknown session';end if;
 elsif p_action in ('add','remove') then
  if m.role<>'admin' then raise exception 'Only the admin adds or removes course content' using errcode='42501';end if;
  if p_action='remove' then
   delete from public.fc_materials where id::text=p_data->>'id';
   if not found then raise exception 'That file was already removed';end if;
  else
   sid:=p_data->>'session';ttl:=trim(coalesce(p_data->>'title',''));aud:=p_data->>'audience';pth:=coalesce(p_data->>'path','');fname:=trim(coalesce(p_data->>'filename',''));
   if not exists(select 1 from public.fc_sessions where id=sid) then raise exception 'Unknown session';end if;
   if length(ttl) not between 1 and 150 then raise exception 'Give the file a title of up to 150 characters';end if;
   if aud is null or aud not in ('learners','staff') then raise exception 'Choose who can see the file';end if;
   if length(fname) not between 1 and 200 or split_part(pth,'/',1)<>sid then raise exception 'Invalid file';end if;
   select coalesce((metadata->>'size')::bigint,0) into size from storage.objects where bucket_id='course-content' and name=pth;
   if not found then raise exception 'The file did not finish uploading. Please try again.';end if;
   insert into public.fc_materials(session_id,title,audience,path,filename,bytes,added_by) values(sid,ttl,aud,pth,fname,size,m.email);
  end if;
 else raise exception 'Unknown action';end if;
 return public.fc_content();
end $$;

revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_can_read_file(text),public.fc_can_manage_files(),public.fc_content(),public.fc_content_write(text,jsonb) from public,anon,authenticated;
grant execute on function public.fc_can_read_file(text),public.fc_can_manage_files(),public.fc_content(),public.fc_content_write(text,jsonb) to authenticated;
commit;
