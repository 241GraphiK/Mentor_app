-- RLS needs an executable helper, but it must derive identity from auth.uid()
-- so a caller cannot probe another learner's access.
CREATE OR REPLACE FUNCTION public.can_access_quiz(_quiz_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.can_access_quiz(_quiz_id, auth.uid());
$$;
REVOKE ALL ON FUNCTION public.can_access_quiz(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_access_quiz(uuid) TO authenticated;

DROP POLICY IF EXISTS "Quizzes viewable by all authenticated" ON public.quizzes;
CREATE POLICY "Learners and quiz owners can view authorized quizzes"
ON public.quizzes
FOR SELECT TO authenticated
USING (public.can_access_quiz(id));

DROP POLICY IF EXISTS "Questions viewable by all authenticated" ON public.questions;
CREATE POLICY "Learners and quiz owners can view authorized questions"
ON public.questions
FOR SELECT TO authenticated
USING (public.can_access_quiz(quiz_id));

-- Keep the two-argument helper private; only trusted server functions use it.
REVOKE ALL ON FUNCTION public.can_access_quiz(uuid, uuid) FROM PUBLIC, anon, authenticated;
