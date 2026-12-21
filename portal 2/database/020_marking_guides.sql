-- 020: marking guide beside each answer (owner's suggestions list, item 5).
-- Run once, after 019. It adds to the database and changes no learner, submission, mark, register or review.
--
--   * fc_marking_guides: one marking rubric per session. Teachers and the admin only; it is kept apart from
--     fc_sessions.content because learners receive that.
--   * fc_marking_guide(session): the only way to read a guide. A learner is refused.
--   * The backup and restore from 019 now include the guides. Backups taken before 020 can still be restored.
-- The guides' text is NOT here, because this repository is public. It is loaded by a separate private script.
begin;

create table if not exists public.fc_marking_guides (
 session_id text primary key references public.fc_sessions(id),
 guide jsonb not null check(jsonb_typeof(guide->'questions')='array'), updated_at timestamptz not null default now()
);
alter table public.fc_marking_guides enable row level security;
revoke all on public.fc_marking_guides from public,anon,authenticated;

create or replace function public.fc_marking_guide(p_session text) returns jsonb language plpgsql stable security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member();
begin
 if not fc_private.is_staff(m.role) then raise exception 'Only teachers and the admin can see marking guides' using errcode='42501';end if;
 return (select guide from public.fc_marking_guides where session_id=p_session);
end $$;

-- Backup: 019's functions do their work as before, and these add the guides.
alter function public.fc_backup(text) rename to backup_019;
alter function public.backup_019(text) set schema fc_private;
create function public.fc_backup(p_kind text default 'downloaded') returns jsonb language plpgsql security definer set search_path='' as $$
declare b jsonb:=fc_private.backup_019(p_kind);
begin
 return jsonb_set(b,'{tables,markingGuides}',(select coalesce(jsonb_agg(to_jsonb(x) order by x.session_id),'[]') from public.fc_marking_guides x));
end $$;

alter function fc_private.put_back(jsonb) rename to put_back_019;
create function fc_private.put_back(t jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare c jsonb:=fc_private.put_back_019(t); n integer;
begin
 insert into public.fc_marking_guides select * from jsonb_populate_recordset(null::public.fc_marking_guides,coalesce(t->'markingGuides','[]')) on conflict do nothing;
 get diagnostics n=row_count;return c||jsonb_build_object('markingGuides',n);
end $$;

revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_marking_guide(text),public.fc_backup(text) from public,anon,authenticated;
grant execute on function public.fc_marking_guide(text),public.fc_backup(text) to authenticated;
commit;
