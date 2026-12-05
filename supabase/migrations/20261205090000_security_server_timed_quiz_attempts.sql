-- Server-authoritative timed quiz attempts.
-- This migration depends on 20261121180000_security_server_side_exam_grading.sql.
CREATE TABLE public.quiz_attempt_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  quiz_id uuid NOT NULL REFERENCES public.quizzes(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  expires_at timestamptz NOT NULL,
  submitted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT quiz_attempt_session_expiry CHECK (expires_at > started_at)
);

ALTER TABLE public.quiz_attempt_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.quiz_attempt_sessions FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.start_quiz_attempt(_quiz_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  _user_id uuid := auth.uid();
  _duration integer;
  _session_id uuid;
  _started_at timestamptz := clock_timestamp();
  _expires_at timestamptz;
BEGIN
  IF _user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;

  SELECT q.duration INTO _duration
  FROM public.quizzes q
  WHERE q.id = _quiz_id;

  IF _duration IS NULL THEN
    RAISE EXCEPTION 'Quiz not found' USING ERRCODE = 'P0002';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.questions q
    JOIN public.question_answer_keys k ON k.question_id = q.id
    WHERE q.quiz_id = _quiz_id
  ) THEN
    RAISE EXCEPTION 'Quiz has no available questions' USING ERRCODE = '22023';
  END IF;

  _expires_at := _started_at + make_interval(mins => _duration);

  INSERT INTO public.quiz_attempt_sessions (quiz_id, user_id, started_at, expires_at)
  VALUES (_quiz_id, _user_id, _started_at, _expires_at)
  RETURNING id INTO _session_id;

  RETURN jsonb_build_object(
    'sessionId', _session_id,
    'startedAt', _started_at,
    'expiresAt', _expires_at,
    'serverNow', clock_timestamp()
  );
END;
$$;

REVOKE ALL ON FUNCTION public.start_quiz_attempt(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_quiz_attempt(uuid) TO authenticated;

-- Replace the previous submit RPC with a session-bound version.
DROP FUNCTION public.submit_quiz_attempt(uuid, jsonb);

CREATE FUNCTION public.submit_quiz_attempt(_quiz_id uuid, _answers jsonb, _session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  _user_id uuid := auth.uid();
  _session public.quiz_attempt_sessions%ROWTYPE;
  _question record;
  _selected jsonb;
  _correct jsonb;
  _option_count integer;
  _earned integer := 0;
  _total integer := 0;
  _percentage integer := 0;
  _review jsonb := '[]'::jsonb;
  _question_review jsonb;
  _xp integer := 0;
  _difficulty text;
  _attempt_id uuid;
  _now timestamptz := clock_timestamp();
BEGIN
  IF _user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;
  IF _answers IS NULL OR jsonb_typeof(_answers) <> 'object' THEN
    RAISE EXCEPTION 'Invalid answer payload' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO _session
  FROM public.quiz_attempt_sessions
  WHERE id = _session_id
    AND quiz_id = _quiz_id
    AND user_id = _user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Attempt session not found' USING ERRCODE = 'P0002';
  END IF;
  IF _session.submitted_at IS NOT NULL THEN
    RAISE EXCEPTION 'Attempt already submitted' USING ERRCODE = '22023';
  END IF;
  IF _now > _session.expires_at THEN
    RAISE EXCEPTION 'Time limit exceeded; answers were not accepted' USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.quizzes q WHERE q.id = _quiz_id) THEN
    RAISE EXCEPTION 'Quiz not found' USING ERRCODE = 'P0002';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM jsonb_object_keys(_answers) AS submitted_key(key)
    WHERE NOT EXISTS (
      SELECT 1 FROM public.questions q
      WHERE q.quiz_id = _quiz_id AND q.id::text = submitted_key.key
    )
  ) THEN
    RAISE EXCEPTION 'Answer payload contains unknown question IDs' USING ERRCODE = '22023';
  END IF;

  SELECT difficulty INTO _difficulty FROM public.quizzes WHERE id = _quiz_id;

  FOR _question IN
    SELECT q.id, q.text, q.type, q.points, q.explanation, q.options,
           k.correct_indices
    FROM public.questions q
    JOIN public.question_answer_keys k ON k.question_id = q.id
    WHERE q.quiz_id = _quiz_id
    ORDER BY q.id
  LOOP
    _total := _total + GREATEST(_question.points, 0);
    _selected := COALESCE(_answers -> _question.id::text, '[]'::jsonb);

    IF jsonb_typeof(_selected) <> 'array' THEN
      RAISE EXCEPTION 'Invalid answer format' USING ERRCODE = '22023';
    END IF;

    SELECT jsonb_array_length(_question.options) INTO _option_count;
    IF EXISTS (
      SELECT 1
      FROM jsonb_array_elements(_selected) AS picked(value)
      WHERE jsonb_typeof(picked.value) <> 'number'
         OR (picked.value::text)::numeric <> trunc((picked.value::text)::numeric)
         OR (picked.value::text)::numeric < 0
         OR (picked.value::text)::numeric >= _option_count
    ) THEN
      RAISE EXCEPTION 'Answer contains an invalid option index' USING ERRCODE = '22023';
    END IF;

    IF (SELECT count(*) FROM jsonb_array_elements(_selected)) <>
       (SELECT count(DISTINCT value) FROM jsonb_array_elements(_selected))
    THEN
      RAISE EXCEPTION 'Duplicate option index' USING ERRCODE = '22023';
    END IF;

    IF _question.type = 'single' AND jsonb_array_length(_selected) > 1 THEN
      RAISE EXCEPTION 'Only one option may be selected' USING ERRCODE = '22023';
    END IF;

    _correct := _question.correct_indices;
    IF (
      SELECT COALESCE(array_agg(value::integer ORDER BY value::integer), ARRAY[]::integer[])
      FROM jsonb_array_elements_text(_selected)
    ) = (
      SELECT COALESCE(array_agg(value::integer ORDER BY value::integer), ARRAY[]::integer[])
      FROM jsonb_array_elements_text(_correct)
    ) THEN
      _earned := _earned + GREATEST(_question.points, 0);
    END IF;

    SELECT COALESCE(jsonb_agg(
      jsonb_build_object(
        'text', option_row.value->>'text',
        'isCorrect', EXISTS (
          SELECT 1 FROM jsonb_array_elements_text(_correct) AS ci(value)
          WHERE ci.value = (option_row.ordinality - 1)::text
        ),
        'selected', EXISTS (
          SELECT 1 FROM jsonb_array_elements_text(_selected) AS si(value)
          WHERE si.value = (option_row.ordinality - 1)::text
        )
      ) ORDER BY option_row.ordinality
    ), '[]'::jsonb)
    INTO _question_review
    FROM jsonb_array_elements(_question.options) WITH ORDINALITY AS option_row(value, ordinality);

    _review := _review || jsonb_build_array(jsonb_build_object(
      'questionId', _question.id,
      'text', _question.text,
      'explanation', _question.explanation,
      'points', _question.points,
      'options', _question_review,
      'correctIndices', _correct,
      'selectedIndices', _selected
    ));
  END LOOP;

  IF _total = 0 THEN
    RAISE EXCEPTION 'This quiz has no scorable questions' USING ERRCODE = '22023';
  END IF;

  _percentage := round((_earned::numeric / _total::numeric) * 100)::integer;

  INSERT INTO public.quiz_attempts (quiz_id, user_id, score, max_score, answers)
  VALUES (_quiz_id, _user_id, _earned, _total, _answers)
  RETURNING id INTO _attempt_id;

  _xp := round((10 + round(_percentage::numeric / 10)) *
    CASE WHEN _difficulty = 'hard' THEN 2
         WHEN _difficulty = 'medium' THEN 1.5
         ELSE 1 END)::integer;

  INSERT INTO public.xp_transactions (user_id, amount, reason)
  VALUES (_user_id, _xp, 'Quiz completed: ' || _quiz_id::text);

  UPDATE public.profiles
  SET xp = xp + _xp,
      gamification_level = GREATEST(1, ((xp + _xp) / 100) + 1)
  WHERE id = _user_id;

  PERFORM public.check_and_award_badges(_user_id);

  UPDATE public.quiz_attempt_sessions
  SET submitted_at = _now
  WHERE id = _session.id;

  RETURN jsonb_build_object(
    'attemptId', _attempt_id,
    'score', _earned,
    'maxScore', _total,
    'percentage', _percentage,
    'xpAwarded', _xp,
    'review', _review
  );
END;
$$;

REVOKE ALL ON FUNCTION public.submit_quiz_attempt(uuid, jsonb, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_quiz_attempt(uuid, jsonb, uuid) TO authenticated;
