-- Run against the connected database after the migration. All changes roll back.
BEGIN;
DO $$
DECLARE
  client_id uuid;
  admin_id uuid;
  before_rows text;
  actual_status public.profile_status;
  actual_name text;
BEGIN
  SELECT p.user_id INTO client_id
  FROM public.profiles p
  WHERE public.has_role(p.user_id, 'client'::public.app_role)
    AND NOT public.has_role(p.user_id, 'admin'::public.app_role)
  LIMIT 1;
  SELECT p.user_id INTO admin_id
  FROM public.profiles p
  WHERE public.has_role(p.user_id, 'admin'::public.app_role)
  LIMIT 1;
  IF client_id IS NULL OR admin_id IS NULL THEN
    RAISE EXCEPTION 'Tests require an existing client and admin profile';
  END IF;
  SELECT md5(string_agg(to_jsonb(p)::text, '' ORDER BY p.user_id))
    INTO before_rows FROM public.profiles p;

  -- An intentional subtransaction rollback leaves even timestamps unchanged.
  BEGIN
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claims', '{}', true);
    UPDATE public.profiles SET status = 'inactive' WHERE user_id = client_id;
    PERFORM set_config('request.jwt.claim.sub', client_id::text, true);
    PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', client_id, 'role', 'authenticated')::text, true);
    IF auth.uid() IS DISTINCT FROM client_id THEN
      RAISE EXCEPTION 'Client JWT simulation failed';
    END IF;

    -- Rule 1: inactive clients cannot reactivate themselves.
    BEGIN
      UPDATE public.profiles SET status = 'active' WHERE user_id = client_id;
      RAISE EXCEPTION 'FAIL: client self-reactivation was allowed';
    EXCEPTION WHEN insufficient_privilege THEN
      IF SQLERRM <> 'Only admins can change profile status' THEN RAISE; END IF;
    END;
    SELECT status INTO actual_status FROM public.profiles WHERE user_id = client_id;
    IF actual_status IS DISTINCT FROM 'inactive'::public.profile_status THEN
      RAISE EXCEPTION 'FAIL: blocked update changed status';
    END IF;

    -- Rule 2: clients can edit their name, including an unchanged status.
    UPDATE public.profiles SET full_name = 'Profile status regression test', status = 'inactive'
      WHERE user_id = client_id;
    SELECT full_name, status INTO actual_name, actual_status
      FROM public.profiles WHERE user_id = client_id;
    IF actual_name IS DISTINCT FROM 'Profile status regression test'
       OR actual_status IS DISTINCT FROM 'inactive'::public.profile_status THEN
      RAISE EXCEPTION 'FAIL: ordinary client name edit was blocked';
    END IF;

    -- Rule 3: admin toggles work in both directions.
    PERFORM set_config('request.jwt.claim.sub', admin_id::text, true);
    PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', admin_id, 'role', 'authenticated')::text, true);
    UPDATE public.profiles SET status = 'active' WHERE user_id = client_id;
    SELECT status INTO actual_status FROM public.profiles WHERE user_id = client_id;
    IF actual_status IS DISTINCT FROM 'active'::public.profile_status THEN
      RAISE EXCEPTION 'FAIL: admin activation failed';
    END IF;
    UPDATE public.profiles SET status = 'inactive' WHERE user_id = client_id;
    SELECT status INTO actual_status FROM public.profiles WHERE user_id = client_id;
    IF actual_status IS DISTINCT FROM 'inactive'::public.profile_status THEN
      RAISE EXCEPTION 'FAIL: admin deactivation failed';
    END IF;

    -- Rule 4: backend calls without a user JWT can change status.
    PERFORM set_config('request.jwt.claim.sub', '', true);
    PERFORM set_config('request.jwt.claims', '{}', true);
    IF auth.uid() IS NOT NULL THEN RAISE EXCEPTION 'Backend JWT simulation failed'; END IF;
    UPDATE public.profiles SET status = 'active' WHERE user_id = client_id;
    SELECT status INTO actual_status FROM public.profiles WHERE user_id = client_id;
    IF actual_status IS DISTINCT FROM 'active'::public.profile_status THEN
      RAISE EXCEPTION 'FAIL: backend activation failed';
    END IF;
    UPDATE public.profiles SET status = 'inactive' WHERE user_id = client_id;
    SELECT status INTO actual_status FROM public.profiles WHERE user_id = client_id;
    IF actual_status IS DISTINCT FROM 'inactive'::public.profile_status THEN
      RAISE EXCEPTION 'FAIL: backend deactivation failed';
    END IF;

    -- Rule 5: active clients cannot change their status either.
    UPDATE public.profiles SET status = 'active' WHERE user_id = client_id;
    PERFORM set_config('request.jwt.claim.sub', client_id::text, true);
    PERFORM set_config('request.jwt.claims', jsonb_build_object('sub', client_id, 'role', 'authenticated')::text, true);
    BEGIN
      UPDATE public.profiles SET status = 'inactive' WHERE user_id = client_id;
      RAISE EXCEPTION 'FAIL: client status change was allowed';
    EXCEPTION WHEN insufficient_privilege THEN
      IF SQLERRM <> 'Only admins can change profile status' THEN RAISE; END IF;
    END;
    RAISE EXCEPTION USING ERRCODE = 'PT001', MESSAGE = 'rollback successful test changes';
  EXCEPTION WHEN SQLSTATE 'PT001' THEN
    NULL;
  END;

  IF (SELECT md5(string_agg(to_jsonb(p)::text, '' ORDER BY p.user_id)) FROM public.profiles p)
     IS DISTINCT FROM before_rows THEN
    RAISE EXCEPTION 'FAIL: profile rows changed after test rollback';
  END IF;
  RAISE NOTICE 'PASS: 5 profile status rules; all profile rows unchanged';
END;
$$;
ROLLBACK;