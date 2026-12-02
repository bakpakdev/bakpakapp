-- Lets the API set a new student's first password without signing them out.
--
-- The "Create a password" step (POST /auth/campus-complete-signup) used to call
-- Supabase's admin updateUserById({ password }). Supabase treats that as a password
-- change and revokes every session the student has, including the one the app is
-- using to finish signup. The app's next refresh then fails, the session is dropped,
-- and tapping "Create account" again signs in with the old temporary password and
-- shows "Invalid login credentials".
--
-- This function writes the bcrypt hash directly (same format Supabase Auth uses), so
-- the session stays alive and no "password changed" email goes out.
-- Only the service role (the backend) can call it.
-- Safe to run more than once. Run in the Supabase SQL Editor.

BEGIN;

CREATE OR REPLACE FUNCTION public.set_signup_password(p_user_id UUID, p_password TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_password IS NULL OR length(p_password) < 6 THEN
    RAISE EXCEPTION 'Password too short';
  END IF;

  UPDATE auth.users
     SET encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf', 10)),
         updated_at = now()
   WHERE id = p_user_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'User not found';
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.set_signup_password(UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_signup_password(UUID, TEXT) TO service_role;

COMMIT;
