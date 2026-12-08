-- Wire up the dormant auto_end_day_policy (previously admin-configurable
-- UI + table with no backend executor at all — see AutoEndDayPolicyConfig.tsx)
-- into an actual automatic checkout at the configured cutoff (default now
-- 21:00 / 9pm, was 22:00 and never enforced).
--
-- Also records WHETHER a checkout was automatic, so expense logic (next
-- migration) can refuse to charge travel for a leg the system guessed the
-- end of, rather than one the field rep actually confirmed.

ALTER TABLE public.auto_end_day_policy ALTER COLUMN auto_close_time SET DEFAULT '21:00:00';
-- Only rows still at the old, never-enforced default move; an admin who
-- already customized this away from 22:00 keeps their own value.
UPDATE public.auto_end_day_policy SET auto_close_time = '21:00:00' WHERE auto_close_time = '22:00:00';
UPDATE public.auto_end_day_policy SET pre_warning_time = '20:30:00' WHERE pre_warning_time = '22:00:00';

ALTER TABLE public.attendance
  ADD COLUMN IF NOT EXISTS check_out_type text NOT NULL DEFAULT 'manual'
    CHECK (check_out_type IN ('manual', 'auto'));

ALTER TABLE public.activity_events
  ADD COLUMN IF NOT EXISTS auto_closed boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION public.run_auto_end_day()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_policy record;
  v_local_now timestamp;
  v_local_date date;
  v_cutoff_ts timestamptz;
  v_att record;
  v_locked_km numeric;
BEGIN
  FOR v_policy IN SELECT * FROM public.auto_end_day_policy WHERE is_enabled LOOP
    v_local_now := now() AT TIME ZONE v_policy.timezone;
    v_local_date := v_local_now::date;
    IF v_local_now::time < v_policy.auto_close_time THEN
      CONTINUE;
    END IF;
    v_cutoff_ts := (v_local_date + v_policy.auto_close_time) AT TIME ZONE v_policy.timezone;

    FOR v_att IN
      SELECT * FROM public.attendance
      WHERE date = v_local_date AND check_in_time IS NOT NULL AND check_out_time IS NULL
    LOOP
      BEGIN
        v_locked_km := public.compute_filtered_distance_km(v_att.user_id, v_att.date);
      EXCEPTION WHEN others THEN
        v_locked_km := NULL;
      END;

      UPDATE public.attendance
        SET check_out_time = v_cutoff_ts,
            check_out_type = 'auto',
            total_hours = ROUND(EXTRACT(EPOCH FROM (v_cutoff_ts - check_in_time)) / 3600.0, 2),
            total_distance_km = COALESCE(v_locked_km, total_distance_km)
        WHERE id = v_att.id;

      IF v_policy.close_in_progress_visits THEN
        UPDATE public.activity_events
          SET status = 'completed',
              end_time = v_cutoff_ts,
              auto_closed = true,
              status_history = COALESCE(status_history, '[]'::jsonb)
                || jsonb_build_object('status', 'completed', 'at', v_cutoff_ts, 'auto', true)
          WHERE user_id = v_att.user_id AND activity_date = v_att.date AND status = 'in_progress';
      END IF;

      IF v_policy.cancel_planned_visits THEN
        UPDATE public.activity_events
          SET status = 'cancelled', auto_closed = true
          WHERE user_id = v_att.user_id AND activity_date = v_att.date AND status = 'planned';
      END IF;

      IF v_policy.mark_unproductive THEN
        UPDATE public.activity_events
          SET outcome = 'Unproductive'
          WHERE user_id = v_att.user_id AND activity_date = v_att.date
            AND status = 'completed' AND outcome IS NULL;
      END IF;

      BEGIN
        INSERT INTO public.notifications (user_id, title, message, type, related_table, related_id, metadata)
        VALUES (
          v_att.user_id,
          'Day auto-closed',
          'You were automatically checked out at '
            || to_char(v_cutoff_ts AT TIME ZONE v_policy.timezone, 'HH12:MI AM')
            || ' because the day was not ended manually.',
          'attendance', 'attendance', v_att.id,
          jsonb_build_object('check_out_type', 'auto')
        );
      EXCEPTION WHEN others THEN
        RAISE WARNING 'auto-end-day notification failed for attendance %: %', v_att.id, SQLERRM;
      END;
    END LOOP;
  END LOOP;
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.run_auto_end_day() FROM PUBLIC, anon, authenticated;

DO $$
BEGIN
  PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname = 'auto-end-day-15min';
  PERFORM cron.schedule('auto-end-day-15min', '*/15 * * * *', 'SELECT public.run_auto_end_day();');
EXCEPTION WHEN others THEN
  RAISE WARNING 'auto-end-day-15min not scheduled: %', SQLERRM;
END $$;
