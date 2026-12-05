-- A client record is stored as a single jsonb blob that each save overwrites in place, so
-- until now there was nothing to go back to: a record emptied by a bad merge, a mis-paste
-- or a stale device was simply gone. This keeps a rolling history of past versions.
--
-- Records are written on a 1-second debounce while typing, so storing every save would be
-- both enormous and useless (twenty revisions would cover about a minute of work). Two
-- rules shape what is kept instead:
--   capture  — at most one revision per client per 15 minutes (BEFORE INSERT trigger)
--   retention — everything from the last 7 days, then one per day back to 90 days
-- which is a few hundred rows per client at worst, and still has Monday's copy on Saturday.

CREATE TABLE IF NOT EXISTS public.client_revisions (
  id bigserial PRIMARY KEY,
  client_id text NOT NULL,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  data jsonb NOT NULL,
  device text,
  -- NULL for an ordinary save. A non-NULL reason ('restore', 'manual') marks a moment the
  -- app wants kept whatever the throttle says — notably the state just before a restore,
  -- so that undoing a restore is always possible.
  reason text,
  saved_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS client_revisions_lookup_idx
  ON public.client_revisions (client_id, saved_at DESC);
CREATE INDEX IF NOT EXISTS client_revisions_user_idx
  ON public.client_revisions (user_id);

ALTER TABLE public.client_revisions ENABLE ROW LEVEL SECURITY;

-- Same isolation as clients: an advisor reaches only their own history. There is no UPDATE
-- policy on purpose — a revision is a record of what was, and nothing should rewrite it.
DROP POLICY IF EXISTS "Advisors read own revisions" ON public.client_revisions;
CREATE POLICY "Advisors read own revisions" ON public.client_revisions
  FOR SELECT TO authenticated USING (auth.uid() = user_id);

DROP POLICY IF EXISTS "Advisors insert own revisions" ON public.client_revisions;
CREATE POLICY "Advisors insert own revisions" ON public.client_revisions
  FOR INSERT TO authenticated WITH CHECK (auth.uid() = user_id);

DROP POLICY IF EXISTS "Advisors delete own revisions" ON public.client_revisions;
CREATE POLICY "Advisors delete own revisions" ON public.client_revisions
  FOR DELETE TO authenticated USING (auth.uid() = user_id);

-- Throttle. Returning NULL from a BEFORE INSERT trigger drops the row silently, which is
-- what we want: the app posts a revision on every save and the database decides whether
-- that save is far enough from the last one to be worth keeping.
CREATE OR REPLACE FUNCTION public.client_revisions_throttle()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE last_at timestamptz;
BEGIN
  SELECT saved_at INTO last_at
    FROM public.client_revisions
   WHERE client_id = NEW.client_id AND user_id = NEW.user_id
   ORDER BY saved_at DESC
   LIMIT 1;

  -- Only a revision that is NEWER than the last one can be throttled. A revision carries
  -- the time of the edit, not of the upload, so an edit made offline on Monday and flushed
  -- on Tuesday arrives backdated — it is a version nothing else holds, and it is kept.
  IF NEW.reason IS NULL
     AND last_at IS NOT NULL
     AND NEW.saved_at > last_at
     AND NEW.saved_at - last_at < interval '15 minutes' THEN
    RETURN NULL;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS client_revisions_throttle_trg ON public.client_revisions;
CREATE TRIGGER client_revisions_throttle_trg
  BEFORE INSERT ON public.client_revisions
  FOR EACH ROW EXECUTE FUNCTION public.client_revisions_throttle();

-- Retention, run after a revision is actually kept. Everything inside 7 days survives; past
-- that only the last revision of each day, and nothing at all past 90 days.
CREATE OR REPLACE FUNCTION public.client_revisions_prune()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  DELETE FROM public.client_revisions r
   WHERE r.client_id = NEW.client_id
     AND r.user_id = NEW.user_id
     AND r.id <> NEW.id
     AND (
       r.saved_at < now() - interval '90 days'
       OR (
         r.reason IS NULL
         AND r.saved_at < now() - interval '7 days'
         AND r.id <> (
           SELECT k.id FROM public.client_revisions k
            WHERE k.client_id = r.client_id
              AND k.user_id = r.user_id
              AND date_trunc('day', k.saved_at) = date_trunc('day', r.saved_at)
            ORDER BY k.saved_at DESC, k.id DESC
            LIMIT 1
         )
       )
     );
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS client_revisions_prune_trg ON public.client_revisions;
CREATE TRIGGER client_revisions_prune_trg
  AFTER INSERT ON public.client_revisions
  FOR EACH ROW EXECUTE FUNCTION public.client_revisions_prune();

GRANT SELECT, INSERT, DELETE ON public.client_revisions TO authenticated;
GRANT USAGE, SELECT ON SEQUENCE public.client_revisions_id_seq TO authenticated;
