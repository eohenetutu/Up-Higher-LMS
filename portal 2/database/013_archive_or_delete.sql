-- 013: dropping a learner has two outcomes: archive (records kept) or delete permanently (records removed).
-- Run once, after 012. Running it changes no learner, submission, mark, register or review by itself.
--
-- Archive is what fc_manage('drop_learner') has done since 006: access goes off, every record stays, and
-- fc_manage('reinstate_learner') brings the learner back exactly where they left off. It is unchanged.
--
-- What it adds: fc_manage('delete_learner', {email, confirm}), admin only, for a current or an archived learner.
--   'confirm' must repeat the learner's email address. In one transaction it removes:
--   * their answers, marks, feedback and contests (fc_responses) and the marking audit trail of that work (fc_marking_log)
--   * their rows in every attendance register, and their place in any "selected learners" release
--   * their profile and its history (fc_members), and their sign-in account (auth.users)
--   There is no undo. Free text a teacher typed in their own teaching review is not searched or changed.
-- The marking log stays append-only for everything else: its lock lets through only the learner being deleted here.
begin;

create or replace function fc_private.marking_log_locked() returns trigger language plpgsql set search_path='' as $$
begin
 if tg_op='DELETE' and old.learner=nullif(current_setting('fc.deleting_learner',true),'') then return old;end if;
 raise exception 'The marking log cannot be changed';
end $$;

-- Keep the 010 body, renamed, behind the new action.
do $$ begin
 if to_regprocedure('fc_private.manage_010(text,jsonb)') is null then
  alter function public.fc_manage(text,jsonb) set schema fc_private;
  alter function fc_private.fc_manage(text,jsonb) rename to manage_010;
 end if;
end $$;
create or replace function public.fc_manage(p_action text,p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare m public.fc_members:=fc_private.member(); t public.fc_members; e text;
begin
 if p_action is distinct from 'delete_learner' then return fc_private.manage_010(p_action,p_data);end if;
 if m.role<>'admin' then raise exception 'Only the admin can delete a learner' using errcode='42501';end if;
 if p_data is null or jsonb_typeof(p_data)<>'object' or length(p_data::text)>5000 then raise exception 'Invalid request';end if;
 e:=lower(trim(coalesce(p_data->>'email','')));
 -- Sessions first, as fc_write does, so a save in progress finishes before the delete or is refused after it.
 perform 1 from public.fc_sessions order by id for update;
 select * into t from public.fc_members where email=e for update;
 if t.email is null or t.role<>'learner' then raise exception 'Choose an enrolled learner';end if;
 if lower(trim(coalesce(p_data->>'confirm','')))<>e then raise exception 'Type the learner''s email address exactly to confirm';end if;

 perform set_config('fc.deleting_learner',e,true);
 delete from public.fc_marking_log where learner=e;
 perform set_config('fc.deleting_learner','',true);
 delete from public.fc_responses where email=e;
 update public.fc_attendance set data=data-e,revision=revision+1 where data ? e;
 -- A release that was only for this learner becomes closed.
 update public.fc_sessions set revision=revision+1,release=release||jsonb_build_object('selected',(release->'selected')-e,
  'mode',case when release->>'mode'='selected' and (release->'selected')-e='[]'::jsonb then 'closed' else release->>'mode' end)
  where release->'selected' ? e;
 delete from public.fc_members where email=e;
 delete from auth.users where lower(email)=e;
 return public.fc_people();
end $$;

revoke all on all functions in schema fc_private from public,anon,authenticated;
revoke all on function public.fc_manage(text,jsonb) from public,anon,authenticated;
grant execute on function public.fc_manage(text,jsonb) to authenticated;
commit;
