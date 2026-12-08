-- Close the "last leg" gap: the trip from the last completed activity's
-- checkout to the day's own check-out was never measured or claimed —
-- buildAutoLines() only ever emits one travel line per *activity*. This
-- adds that leg, computed and persisted only on a MANUAL checkout
-- (src/hooks/useAttendance.ts checkOut(), via activityTravel.ts's new
-- computeTravelForCheckOut()) — never on the automatic one from
-- run_auto_end_day() in the previous migration, which is exactly how
-- "no expense for an automatic checkout's last leg" is enforced: the
-- auto path simply never writes these columns, so they stay null and
-- buildAutoLines() (see the TS change alongside this migration) skips
-- the line entirely.

ALTER TABLE public.attendance
  ADD COLUMN IF NOT EXISTS last_leg_distance_km numeric,
  ADD COLUMN IF NOT EXISTS last_leg_time_mins integer,
  ADD COLUMN IF NOT EXISTS last_leg_from_activity_id uuid,
  ADD COLUMN IF NOT EXISTS last_leg_from_at timestamptz;

-- Extract the rate-resolution body of get_activity_travel_expense into a
-- shared helper so a second caller (the checkout leg, below) doesn't
-- duplicate ~150 lines of TA/vehicle rate logic. Behavior-preserving: the
-- existing function becomes a thin wrapper with the same signature/output.
CREATE OR REPLACE FUNCTION public._resolve_travel_rate(
  _user_id uuid, _date date, _vehicle_id uuid, _vehicle_source text, _km numeric
)
RETURNS json
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_cfg RECORD;
  v_ta_type text := 'from_gps';
  v_ta_amount numeric := 0;
  v_ta_rate numeric := 0;
  v_default_on boolean := true;
  v_override numeric;
  v_person_custom boolean := false;
  v_person_source text := 'default';
  v_group_id uuid;
  v_manager_id uuid;
  v_vehicle_name text;
  v_is_no_vehicle boolean := false;
  v_vehicle_fixed numeric := 0;
  v_vuo_rate numeric;
  v_vuo_fixed numeric;
  v_vehicle_rate numeric;
  v_hist_rate numeric;
  v_rate numeric;
  v_amount numeric;
  v_source text;
BEGIN
  -- Company default
  SELECT * INTO v_cfg FROM public.expense_master_config ORDER BY updated_at DESC LIMIT 1;
  IF v_cfg.id IS NOT NULL THEN
    v_ta_type := COALESCE(v_cfg.ta_type, 'from_gps');
    v_ta_amount := COALESCE(v_cfg.fixed_ta_amount, 0);
    v_ta_rate := COALESCE(v_cfg.ta_per_km_rate, 0);
    v_default_on := COALESCE(v_cfg.ta_default_enabled, true);
  END IF;
  IF NOT v_default_on THEN v_ta_amount := 0; v_ta_rate := 0; END IF;

  -- The person's own TA (same order as the monthly summary)
  SELECT reporting_manager_id INTO v_manager_id FROM public.users WHERE id = _user_id;
  SELECT amount INTO v_override FROM public.expense_overrides WHERE field='ta' AND ref_type='user' AND ref_id=_user_id;
  IF v_override IS NOT NULL THEN
    IF v_ta_type='fixed' THEN v_ta_amount := v_override; ELSE v_ta_rate := v_override; END IF;
    v_person_custom := true; v_person_source := 'user';
  ELSE
    SELECT g.id INTO v_group_id FROM public.expense_groups g
      JOIN public.expense_group_members m ON m.group_id=g.id
      WHERE m.user_id=_user_id AND g.is_active
        AND (COALESCE(g.fixed_ta_amount,0) > 0 OR COALESCE(g.ta_per_km_rate,0) > 0)
      ORDER BY g.created_at LIMIT 1;
    IF v_group_id IS NOT NULL THEN
      SELECT fixed_ta_amount, ta_per_km_rate INTO v_ta_amount, v_ta_rate FROM public.expense_groups WHERE id=v_group_id;
      v_person_custom := true; v_person_source := 'row';
    ELSE
      IF v_manager_id IS NOT NULL THEN
        SELECT amount INTO v_override FROM public.expense_overrides WHERE field='ta' AND ref_type='team' AND ref_id=v_manager_id;
        IF v_override IS NOT NULL THEN
          IF v_ta_type='fixed' THEN v_ta_amount := v_override; ELSE v_ta_rate := v_override; END IF;
          v_person_custom := true; v_person_source := 'team';
        END IF;
      END IF;
      IF NOT v_person_custom THEN
        SELECT g.id INTO v_group_id FROM public.expense_groups g
          JOIN public.user_security_profiles usp ON usp.profile_id = ANY(g.role_ids)
          WHERE usp.user_id = _user_id AND g.is_active
          ORDER BY g.created_at LIMIT 1;
        IF v_group_id IS NOT NULL THEN
          SELECT COALESCE(fixed_ta_amount,0), COALESCE(ta_per_km_rate,0) INTO v_ta_amount, v_ta_rate
            FROM public.expense_groups WHERE id=v_group_id;
          v_person_custom := true; v_person_source := 'role';
        END IF;
      END IF;
    END IF;
  END IF;

  -- Vehicle: already resolved by the caller (activity's own, else the day's)
  IF _vehicle_id IS NOT NULL THEN
    SELECT name, COALESCE(is_no_vehicle,false), COALESCE(fixed_ta_amount,0)
      INTO v_vehicle_name, v_is_no_vehicle, v_vehicle_fixed
      FROM public.vehicle_types WHERE id = _vehicle_id;
    SELECT per_km_rate, fixed_ta_amount INTO v_vuo_rate, v_vuo_fixed
      FROM public.vehicle_user_overrides WHERE vehicle_type_id = _vehicle_id AND user_id = _user_id;
    SELECT per_km_rate INTO v_vehicle_rate FROM public.vehicle_rate_history
      WHERE vehicle_type_id = _vehicle_id AND effective_from <= _date AND (effective_to IS NULL OR effective_to >= _date)
      ORDER BY effective_from DESC LIMIT 1;
  END IF;

  IF v_is_no_vehicle THEN
    v_rate := 0; v_amount := 0; v_source := 'no_vehicle';
  ELSIF v_ta_type = 'fixed' THEN
    IF _vehicle_id IS NOT NULL AND v_vuo_fixed IS NOT NULL THEN
      v_rate := v_vuo_fixed; v_source := 'personal_vehicle';
    ELSIF _vehicle_id IS NOT NULL AND v_vehicle_fixed > 0 THEN
      v_rate := v_vehicle_fixed; v_source := 'vehicle';
    ELSE
      v_rate := v_ta_amount; v_source := v_person_source;
    END IF;
    v_amount := v_rate;
  ELSE
    IF _vehicle_id IS NOT NULL AND v_vuo_rate IS NOT NULL THEN
      v_rate := v_vuo_rate; v_source := 'personal_vehicle';
    ELSIF _vehicle_id IS NOT NULL AND v_vehicle_rate IS NOT NULL THEN
      v_rate := v_vehicle_rate; v_source := 'vehicle';
    ELSIF v_person_custom THEN
      v_rate := v_ta_rate; v_source := v_person_source;
    ELSE
      IF v_default_on THEN
        SELECT per_km_rate INTO v_hist_rate FROM public.ta_rate_history
          WHERE effective_from <= _date AND (effective_to IS NULL OR effective_to >= _date)
          ORDER BY effective_from DESC LIMIT 1;
      END IF;
      v_rate := CASE WHEN v_default_on THEN COALESCE(v_hist_rate, v_ta_rate) ELSE 0 END;
      v_source := 'default';
    END IF;
    v_amount := CASE WHEN _km IS NULL THEN NULL ELSE round(_km * v_rate, 2) END;
  END IF;

  RETURN json_build_object(
    'method', v_ta_type,
    'vehicle_id', _vehicle_id,
    'vehicle_name', v_vehicle_name,
    'vehicle_source', _vehicle_source,
    'is_no_vehicle', v_is_no_vehicle,
    'km', _km,
    'rate', v_rate,
    'rate_source', v_source,
    'amount', v_amount
  );
END;
$function$;

REVOKE EXECUTE ON FUNCTION public._resolve_travel_rate(uuid, date, uuid, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._resolve_travel_rate(uuid, date, uuid, text, numeric) TO authenticated, service_role;

-- Same signature/behavior as before — now a thin wrapper around the shared helper.
CREATE OR REPLACE FUNCTION public.get_activity_travel_expense(_activity_id uuid)
RETURNS json
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_act RECORD;
  v_vehicle_id uuid;
  v_vehicle_source text;
  v_km numeric;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;

  SELECT id, user_id, activity_date, vehicle_type_id, travel_distance_km, manual_distance_km
    INTO v_act FROM public.activity_events WHERE id = _activity_id;
  IF v_act.id IS NULL THEN RETURN NULL; END IF;

  IF v_act.user_id IS DISTINCT FROM auth.uid()
     AND NOT public.has_role(auth.uid(), 'admin'::public.app_role)
     AND NOT EXISTS (SELECT 1 FROM public.get_user_hierarchy(auth.uid()) h WHERE h.user_id = v_act.user_id)
  THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  v_vehicle_id := v_act.vehicle_type_id;
  IF v_vehicle_id IS NOT NULL THEN
    v_vehicle_source := 'activity';
  ELSE
    SELECT vehicle_type_id INTO v_vehicle_id FROM public.daily_vehicle_selections
      WHERE user_id = v_act.user_id AND activity_date = v_act.activity_date::date;
    IF v_vehicle_id IS NOT NULL THEN v_vehicle_source := 'day'; END IF;
  END IF;

  v_km := COALESCE(v_act.manual_distance_km, v_act.travel_distance_km);

  RETURN public._resolve_travel_rate(v_act.user_id, v_act.activity_date::date, v_vehicle_id, v_vehicle_source, v_km);
END;
$function$;

-- New: prices the checkout-travel leg the same way, sourced from attendance
-- instead of an activity. No per-leg vehicle picker exists for this trip,
-- so it falls back straight to the day's chosen vehicle.
CREATE OR REPLACE FUNCTION public.get_checkout_travel_expense(_attendance_id uuid)
RETURNS json
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_att RECORD;
  v_vehicle_id uuid;
  v_vehicle_source text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;

  SELECT id, user_id, date, last_leg_distance_km, check_out_type
    INTO v_att FROM public.attendance WHERE id = _attendance_id;
  IF v_att.id IS NULL THEN RETURN NULL; END IF;
  -- An automatic checkout never has a last leg to price.
  IF v_att.check_out_type <> 'manual' OR v_att.last_leg_distance_km IS NULL THEN RETURN NULL; END IF;

  IF v_att.user_id IS DISTINCT FROM auth.uid()
     AND NOT public.has_role(auth.uid(), 'admin'::public.app_role)
     AND NOT EXISTS (SELECT 1 FROM public.get_user_hierarchy(auth.uid()) h WHERE h.user_id = v_att.user_id)
  THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  SELECT vehicle_type_id INTO v_vehicle_id FROM public.daily_vehicle_selections
    WHERE user_id = v_att.user_id AND activity_date = v_att.date;
  IF v_vehicle_id IS NOT NULL THEN v_vehicle_source := 'day'; END IF;

  RETURN public._resolve_travel_rate(v_att.user_id, v_att.date, v_vehicle_id, v_vehicle_source, v_att.last_leg_distance_km);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.get_checkout_travel_expense(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_checkout_travel_expense(uuid) TO authenticated, service_role;
