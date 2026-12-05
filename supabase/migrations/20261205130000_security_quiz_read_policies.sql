-- Keep direct REST reads aligned with the same audience rules used by the RPCs.
DROP POLICY IF EXISTS "Quizzes viewable by all authenticated" ON public.quizzes;
CREATE POLICY "Learners and quiz owners can view authorized quizzes"
ON public.quizzes
FOR SELECT TO authenticated
USING (public.can_access_quiz(id, auth.uid()));

DROP POLICY IF EXISTS "Questions viewable by all authenticated" ON public.questions;
CREATE POLICY "Learners and quiz owners can view authorized questions"
ON public.questions
FOR SELECT TO authenticated
USING (public.can_access_quiz(quiz_id, auth.uid()));

-- The helper is internal to SECURITY DEFINER RPCs; do not expose arbitrary
-- user-ID authorization probes to ordinary authenticated clients.
REVOKE ALL ON FUNCTION public.can_access_quiz(uuid, uuid) FROM PUBLIC, anon, authenticated;
