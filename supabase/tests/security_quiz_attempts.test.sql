-- pgTAP regression checks for server-authoritative quiz attempts.
-- Run with: supabase test db
BEGIN;
SELECT plan(14);

SELECT has_table('public', 'quiz_attempt_sessions', 'attempt sessions table exists');
SELECT has_column('public', 'quiz_attempt_sessions', 'answers', 'answers are persisted on the server');
SELECT ok(
  (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.quiz_attempt_sessions'::regclass),
  'attempt sessions have RLS enabled'
);
SELECT ok(
  NOT has_table_privilege('authenticated', 'public.quiz_attempt_sessions', 'SELECT'),
  'authenticated clients cannot read attempt sessions directly'
);
SELECT ok(
  NOT has_table_privilege('authenticated', 'public.quiz_attempt_sessions', 'INSERT'),
  'authenticated clients cannot create attempt sessions directly'
);
SELECT ok(
  NOT has_table_privilege('authenticated', 'public.question_answer_keys', 'SELECT'),
  'authenticated clients cannot read answer keys directly'
);
SELECT ok(
  NOT has_table_privilege('anon', 'public.question_answer_keys', 'SELECT'),
  'anonymous clients cannot read answer keys'
);
SELECT ok(
  has_function_privilege('authenticated', 'public.start_quiz_attempt(uuid)', 'EXECUTE'),
  'authenticated users can start attempts through the RPC'
);
SELECT ok(
  has_function_privilege('authenticated', 'public.save_quiz_attempt_answer(uuid, uuid, jsonb)', 'EXECUTE'),
  'authenticated users can save answers through the RPC'
);
SELECT ok(
  has_function_privilege('authenticated', 'public.submit_quiz_attempt(uuid, uuid)', 'EXECUTE'),
  'authenticated users can submit through the server grading RPC'
);
SELECT ok(
  NOT has_function_privilege('anon', 'public.start_quiz_attempt(uuid)', 'EXECUTE'),
  'anonymous users cannot start attempts'
);
SELECT ok(
  NOT has_function_privilege('anon', 'public.submit_quiz_attempt(uuid, uuid)', 'EXECUTE'),
  'anonymous users cannot submit attempts'
);
SELECT ok(
  NOT has_function_privilege('authenticated', 'public.can_access_quiz(uuid, uuid)', 'EXECUTE'),
  'authenticated clients cannot probe access for arbitrary user IDs'
);
SELECT ok(
  NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename IN ('quizzes', 'questions')
      AND policyname IN (
        'Quizzes viewable by all authenticated',
        'Questions viewable by all authenticated'
      )
  ),
  'legacy unrestricted quiz and question read policies are absent'
);

SELECT * FROM finish();
ROLLBACK;
