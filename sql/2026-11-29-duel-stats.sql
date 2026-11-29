-- Trajne pobede u dvoboju (medalja „Највише добијених двобоја“).
-- challenges se čiste posle 24h, pa se medalja ne sme oslanjati samo na njih.

create table if not exists public.duel_stats (
  nickname text primary key,
  wins integer not null default 0,
  last_at timestamptz,
  updated_at timestamptz not null default now()
);

create index if not exists duel_stats_wins_idx
on public.duel_stats (wins desc, last_at desc nulls last);

grant select, insert, update, delete on public.duel_stats to anon;

alter table public.duel_stats enable row level security;

drop policy if exists "duel_stats_read" on public.duel_stats;
create policy "duel_stats_read"
on public.duel_stats
for select
to anon
using (true);

drop policy if exists "duel_stats_write" on public.duel_stats;
create policy "duel_stats_write"
on public.duel_stats
for all
to anon
using (true)
with check (true);

create or replace function public.record_duel_stats()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  forfeit_marker constant text := '__FORFEIT__';
  winner_role text := null;
  winner_name text;
  c_word text;
  o_word text;
  c_forfeit boolean;
  o_forfeit boolean;
  c_len integer;
  o_len integer;
  c_ms integer;
  o_ms integer;
  played_at timestamptz;
begin
  if lower(coalesce(new.tiebreak_status, '')) <> 'done'
    or lower(coalesce(old.tiebreak_status, '')) = 'done'
  then
    return new;
  end if;

  c_word := new.tiebreak_creator_word;
  o_word := new.tiebreak_opponent_word;
  c_forfeit := coalesce(c_word, '') = forfeit_marker;
  o_forfeit := coalesce(o_word, '') = forfeit_marker;

  if c_forfeit <> o_forfeit then
    winner_role := case when c_forfeit then 'opponent' else 'creator' end;
  elsif c_word is not null and o_word is not null then
    c_len := char_length(nullif(c_word, forfeit_marker));
    o_len := char_length(nullif(o_word, forfeit_marker));
    c_len := coalesce(c_len, 0);
    o_len := coalesce(o_len, 0);
    if c_len > o_len then
      winner_role := 'creator';
    elsif o_len > c_len then
      winner_role := 'opponent';
    else
      c_ms := new.tiebreak_creator_ms;
      o_ms := new.tiebreak_opponent_ms;
      if c_ms is not null and o_ms is not null then
        if c_ms <> o_ms then
          winner_role := case when c_ms < o_ms then 'creator' else 'opponent' end;
        else
          winner_role := case
            when coalesce(new.tiebreak_started_by, '') = 'opponent' then 'opponent'
            else 'creator'
          end;
        end if;
      elsif c_len > 0 and lower(c_word) <> lower(o_word) then
        winner_role := case
          when public.challenge_tiebreak_sort_key(c_word) collate "C"
             > public.challenge_tiebreak_sort_key(o_word) collate "C"
            then 'creator'
          else 'opponent'
        end;
      end if;
    end if;
  end if;

  if winner_role is null then
    return new;
  end if;

  winner_name := btrim(coalesce(
    case when winner_role = 'creator' then new.creator else new.opponent end,
    ''
  ));
  if winner_name = '' then
    return new;
  end if;

  played_at := coalesce(
    new.tiebreak_started_at,
    case when winner_role = 'creator' then new.creator_played_at else new.opponent_played_at end,
    now()
  );

  insert into public.duel_stats (nickname, wins, last_at, updated_at)
  values (winner_name, 1, played_at, now())
  on conflict (nickname) do update set
    wins = public.duel_stats.wins + 1,
    last_at = greatest(public.duel_stats.last_at, excluded.last_at),
    updated_at = now();

  return new;
end;
$$;

drop trigger if exists challenges_record_duel_stats on public.challenges;
create trigger challenges_record_duel_stats
after update of tiebreak_status on public.challenges
for each row execute function public.record_duel_stats();

-- Backfill iz preostalih završenih dvoboja (stare kartice su već obrisane).
insert into public.duel_stats (nickname, wins, last_at, updated_at)
select
  btrim(case
    when winner_role = 'creator' then creator
    else opponent
  end) as nickname,
  count(*)::integer as wins,
  max(coalesce(tiebreak_started_at, creator_played_at, opponent_played_at)) as last_at,
  now() as updated_at
from (
  select
    creator,
    opponent,
    tiebreak_started_at,
    creator_played_at,
    opponent_played_at,
    case
      when coalesce(tiebreak_creator_word, '') = '__FORFEIT__'
        and coalesce(tiebreak_opponent_word, '') <> '__FORFEIT__' then 'opponent'
      when coalesce(tiebreak_opponent_word, '') = '__FORFEIT__'
        and coalesce(tiebreak_creator_word, '') <> '__FORFEIT__' then 'creator'
      when tiebreak_creator_word is null or tiebreak_opponent_word is null then null
      when char_length(nullif(tiebreak_creator_word, '__FORFEIT__'))
         > char_length(nullif(tiebreak_opponent_word, '__FORFEIT__')) then 'creator'
      when char_length(nullif(tiebreak_opponent_word, '__FORFEIT__'))
         > char_length(nullif(tiebreak_creator_word, '__FORFEIT__')) then 'opponent'
      when tiebreak_creator_ms is not null and tiebreak_opponent_ms is not null
        and tiebreak_creator_ms <> tiebreak_opponent_ms
        then case when tiebreak_creator_ms < tiebreak_opponent_ms then 'creator' else 'opponent' end
      when tiebreak_creator_ms is not null and tiebreak_opponent_ms is not null
        then case when coalesce(tiebreak_started_by, '') = 'opponent' then 'opponent' else 'creator' end
      else null
    end as winner_role
  from public.challenges
  where lower(coalesce(tiebreak_status, '')) = 'done'
) scored
where winner_role is not null
  and btrim(case when winner_role = 'creator' then creator else opponent end) <> ''
group by 1
on conflict (nickname) do update set
  wins = greatest(public.duel_stats.wins, excluded.wins),
  last_at = greatest(public.duel_stats.last_at, excluded.last_at),
  updated_at = now();

notify pgrst, 'reload schema';
