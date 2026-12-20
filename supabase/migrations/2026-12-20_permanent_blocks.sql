-- Permanent blocks: a block the owner sets that neither person can undo from the app.
--
-- A block row is otherwise the blocker's to delete ("blocks: delete own"). A permanent one is
-- refused at delete time with an error rather than filtered out by the policy, so the app's
-- Unblock sees the failure and puts the block back on screen instead of showing an unblock that
-- did not happen. Only the app's own roles are refused: deleting the account still cascades its
-- blocks away (referential actions run as the table owner), and the owner can still remove one
-- from the database.
--
-- The app cannot make a block permanent: a permanent flag on an insert from the app is cleared.
-- There is no update policy on blocks, so it cannot be changed afterwards either.

alter table public.blocks add column if not exists permanent boolean not null default false;

create or replace function public.blocks_guard_permanent()
returns trigger
language plpgsql
set search_path = public
as $$
begin
    if current_user in ('authenticated', 'anon') then
        if tg_op = 'INSERT' then
            new.permanent := false;
            return new;
        elsif tg_op = 'DELETE' and old.permanent then
            raise exception 'This block cannot be removed' using errcode = '42501';
        end if;
    end if;
    return coalesce(new, old);
end;
$$;

drop trigger if exists blocks_guard_permanent_trigger on public.blocks;
create trigger blocks_guard_permanent_trigger
    before insert or delete on public.blocks
    for each row execute function public.blocks_guard_permanent();
