-- Harden timed quiz access and persist learner answers between refreshes.
ALTER TABLE public.quiz_attempt_sessions
  ADD COLUMN IF NOT EXISTS answers jsonb NOT NULL DEFAULT '{}'::jsonb;

ALTER TABLE public.quiz_attempt_sessions
  DROP CONSTRAINT IF EXISTS quiz_attempt_sessions_answers_object;
ALTER TABLE public.quiz_attempt_sessions
  ADD CONSTRAINT quiz_attempt_sessions_answers_object
  CHECK (jsonb_typeof(answers) = 'object');

CREATE OR REPLACE FUNCTION public.can_access_quiz(_quiz_id uuid, _user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.quizzes q
    JOIN public.modules m ON m.id = q.module_id
    WHERE q.id = _quiz_id
      AND (
        m.teacher_id = _user_id
        OR public.has_role(_user_id, 'admin'::public.app_role)
        OR (
          NOT EXISTS (
            SELECT 1 FROM public.class_modules cm
            WHERE cm.module_id = m.id
          )
        )
        OR EXISTS (
          SELECT 1
          FROM public.class_modules cm
          JOIN public.classes c ON c.id = cm.class_id
          WHERE cm.module_id = m.id
            AND (
              c.teacher_id = _user_id
              OR public.is_class_member(c.id, _user_id)
            )
        )
      )
  );
$$;

REVOKE ALL ON FUNCTION public.can_access_quiz(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_access_quiz(uuid, uuid) TO authenticated;

CREATE OR REPLACE FUNCTION public.start_quiz_attempt(_quiz_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  _user_id uuid := auth.uid();
  _duration integer;
  _session public.quiz_attempt_sessions%ROWTYPE;
  _started_at timestamptz := clock_timestamp();
  _expires_at timestamptz;
BEGIN
  IF _user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;
  IF NOT public.can_access_quiz(_quiz_id, _user_id) THEN
    RAISE EXCEPTION 'You are not allowed to access this quiz' USING ERRCODE = '42501';
  END IF;

  SELECT q.duration INTO _duration
  FROM public.quizzes q WHERE q.id = _quiz_id;
  IF _duration IS NULL OR _duration < 1 OR _duration > 300 THEN
    RAISE EXCEPTION 'Quiz not found or invalid duration' USING ERRCODE = 'P0002';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.questions q
    JOIN public.question_answer_keys k ON k.question_id = q.id
    WHERE q.quiz_id = _quiz_id
  ) THEN
    RAISE EXCEPTION 'Quiz has no available questions' USING ERRCODE = '22023';
  END IF;

  -- Serialize session creation for this learner and quiz; resume an active session.
  PERFORM pg_advisory_xact_lock(hashtextextended(_user_id::text || ':' || _quiz_id::text, 0));
  SELECT * INTO _session
  FROM public.quiz_attempt_sessions
  WHERE quiz_id = _quiz_id
    AND user_id = _user_id
    AND submitted_at IS NULL
    AND expires_at > clock_timestamp()
  ORDER BY started_at DESC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    _expires_at := _started_at + make_interval(mins => _duration);
    INSERT INTO public.quiz_attempt_sessions (quiz_id, user_id, started_at, expires_at)
    VALUES (_quiz_id, _user_id, _started_at, _expires_at)
    RETURNING * INTO _session;
  END IF;

  RETURN jsonb_build_object(
    'sessionId', _session.id,
    'startedAt', _session.started_at,
    'expiresAt', _session.expires_at,
    'serverNow', clock_timestamp(),
    'answers', _session.answers
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.save_quiz_attempt_answer(
  _session_id uuid,
  _question_id uuid,
  _selected_indices jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  _session public.quiz_attempt_sessions%ROWTYPE;
  _question public.questions%ROWTYPE;
  _option_count integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required' USING ERRCODE = '42501';
  END IF;
  IF _selected_indices IS NULL OR jsonb_typeof(_selected_indices) <> 'array' THEN
    RAISE EXCEPTION 'Selected options must be an array' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO _session
  FROM public.quiz_attempt_sessions
  WHERE id = _session_id AND user_id = auth.uid()
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Attempt session not found' USING ERRCODE = 'P0002';
  END IF;
  IF _session.submitted_at IS NOT NULL OR clock_timestamp() > _session.expires_at THEN
    RAISE EXCEPTION 'Attempt is no longer active' USING ERRCODE = '22023';
  END IF;
  IF NOT public.can_access_quiz(_session.quiz_id, auth.uid()) THEN
    RAISE EXCEPTION 'Quiz access is no longer authorized' USING ERRCODE = '42501';
  END IF;

  SELECT * INTO _question
  FROM public.questions
  WHERE id = _question_id AND quiz_id = _session.quiz_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Question does not belong to this quiz' USING ERRCODE = '22023';
  END IF;

  _option_count := jsonb_array_length(_question.options);
  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(_selected_indices) AS picked(value)
    WHERE jsonb_typeof(picked.value) <> 'number'
       OR picked.value::text !~ '^(0|[1-9][0-9]*)$'
       OR (picked.value::text)::integer >= _option_count
  ) THEN
    RAISE EXCEPTION 'Invalid selected option index' USING ERRCODE = '22023';
  END IF;
  IF (SELECT count(*) FROM jsonb_array_elements(_selected_indices)) <>
     (SELECT count(DISTINCT value) FROM jsonb_array_elements(_selected_indices)) THEN
    RAISE EXCEPTION 'Duplicate selected option index' USING ERRCODE = '22023';
  END IF;
  IF _question.type = 'single' AND jsonb_array_length(_selected_indices) > 1 THEN
    RAISE EXCEPTION 'Only one option may be selected' USING ERRCODE = '22023';
  END IF;

  UPDATE public.quiz_attempt_sessions
  SET answers = jsonb_set(answers, ARRAY[_question_id::text], _selected_indices, true)
  WHERE id = _session_id;
END;
$$;

REVOKE ALL ON FUNCTION public.save_quiz_attempt_answer(uuid, uuid, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_quiz_attempt_answer(uuid, uuid, jsonb) TO authenticated;

-- The browser no longer sends answers at submission time: only the saved server
-- session is graded, preventing forged or stale client payloads.
DROP FUNCTION IF EXISTS public.submit_quiz_attempt(uuid, jsonb, uuid);
DROP FUNCTION IF EXISTS public.submit_quiz_attempt(uuid, jsonb);

CREATE FUNCTION public.submit_quiz_attempt(_quiz_id uuid, _session_id uuid)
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

  SELECT * INTO _session
  FROM public.quiz_attempt_sessions
  WHERE id = _session_id AND quiz_id = _quiz_id AND user_id = _user_id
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
  IF NOT public.can_access_quiz(_quiz_id, _user_id) THEN
    RAISE EXCEPTION 'Quiz access is no longer authorized' USING ERRCODE = '42501';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_object_keys(_session.answers) AS submitted_key(key)
    WHERE NOT EXISTS (
      SELECT 1 FROM public.questions q
      WHERE q.quiz_id = _quiz_id AND q.id::text = submitted_key.key
    )
  ) THEN
    RAISE EXCEPTION 'Saved answers contain unknown question IDs' USING ERRCODE = '22023';
  END IF;

  SELECT difficulty INTO _difficulty FROM public.quizzes WHERE id = _quiz_id;

  FOR _question IN
    SELECT q.id, q.text, q.type, q.points, q.explanation, q.options, k.correct_indices
    FROM public.questions q
    JOIN public.question_answer_keys k ON k.question_id = q.id
    WHERE q.quiz_id = _quiz_id
    ORDER BY q.id
  LOOP
    _total := _total + GREATEST(_question.points, 0);
    _selected := COALESCE(_session.answers -> _question.id::text, '[]'::jsonb);
    _correct := _question.correct_indices;

    IF jsonb_typeof(_selected) <> 'array' THEN
      RAISE EXCEPTION 'Invalid saved answer format' USING ERRCODE = '22023';
    END IF;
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
      'questionId', _question.id, 'text', _question.text,
      'explanation', _question.explanation, 'points', _question.points,
      'options', _question_review
    ));
  END LOOP;

  IF _total <= 0 THEN
    RAISE EXCEPTION 'This quiz has no scorable questions' USING ERRCODE = '22023';
  END IF;
  _percentage := round((_earned::numeric / _total::numeric) * 100)::integer;

  INSERT INTO public.quiz_attempts (quiz_id, user_id, score, max_score, answers)
  VALUES (_quiz_id, _user_id, _earned, _total, _session.answers)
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

  UPDATE public.quiz_attempt_sessions SET submitted_at = _now WHERE id = _session.id;

  RETURN jsonb_build_object(
    'attemptId', _attempt_id, 'score', _earned, 'maxScore', _total,
    'percentage', _percentage, 'xpAwarded', _xp, 'review', _review
  );
END;
$$;

REVOKE ALL ON FUNCTION public.submit_quiz_attempt(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_quiz_attempt(uuid, uuid) TO authenticated;
