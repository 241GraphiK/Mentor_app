import { useState, useEffect, useRef, useCallback } from "react";
import { useParams, Link } from "react-router-dom";
import { ArrowLeft, Clock, CheckCircle2, XCircle, AlertCircle, Zap } from "lucide-react";
import AppLayout from "@/components/layout/AppLayout";
import { Button } from "@/components/ui/button";
import { Progress } from "@/components/ui/progress";
import { supabase } from "@/integrations/supabase/client";
import { useAuth } from "@/hooks/use-auth";
import { toast } from "sonner";
import { cn } from "@/lib/utils";

interface QuizData {
  id: string; title: string; description: string | null; difficulty: string; duration: number;
}
interface QuestionData {
  id: string; text: string; explanation: string | null; difficulty: string; points: number; type: string;
  options: { text: string }[];
}
interface QuizReviewQuestion {
  questionId: string;
  text: string;
  explanation: string | null;
  points: number;
  options: { text: string; isCorrect: boolean; selected: boolean }[];
}
interface QuizResult {
  attemptId: string;
  score: number;
  maxScore: number;
  percentage: number;
  xpAwarded: number;
  review: QuizReviewQuestion[];
}

export default function QuizTakePage() {
  const { id } = useParams();
  const { user, refreshProfile } = useAuth();

  const [quiz, setQuiz] = useState<QuizData | null>(null);
  const [questions, setQuestions] = useState<QuestionData[]>([]);
  const [loading, setLoading] = useState(true);
  const [started, setStarted] = useState(false);
  const [currentQ, setCurrentQ] = useState(0);
  const [answers, setAnswers] = useState<Record<string, number[]>>({});
  const [showResults, setShowResults] = useState(false);
  const [result, setResult] = useState<QuizResult | null>(null);
  const [saving, setSaving] = useState(false);
  const [sessionId, setSessionId] = useState<string | null>(null);
  const [expiresAt, setExpiresAt] = useState<number | null>(null);
  const [serverOffset, setServerOffset] = useState(0);
  const [remainingSeconds, setRemainingSeconds] = useState(0);
  const [starting, setStarting] = useState(false);
  const [autoSubmitFailed, setAutoSubmitFailed] = useState(false);
  const answerSaveQueues = useRef(new Map<string, Promise<void>>());
  const autoSubmitTriggered = useRef(false);

  useEffect(() => {
    const fetch = async () => {
      if (!id) return;
      const [quizRes, questionsRes] = await Promise.all([
        supabase.from("quizzes").select("*").eq("id", id).maybeSingle(),
        supabase.from("questions").select("id, text, explanation, difficulty, points, type, options").eq("quiz_id", id),
      ]);
      if (quizRes.data) setQuiz(quizRes.data);
      if (questionsRes.data) {
        setQuestions(questionsRes.data.map(q => ({
          ...q,
          options: Array.isArray(q.options) ? (q.options as { text: string }[]) : [],
        })));
      }
      setLoading(false);
    };
    fetch();
  }, [id]);

  const totalQ = questions.length;
  const question = questions[currentQ];
  const progress = totalQ > 0 ? ((currentQ + 1) / totalQ) * 100 : 0;

  const toggleAnswer = (questionId: string, optionIndex: number, type: string) => {
    const current = answers[questionId] || [];
    const selected = type === "single"
      ? [optionIndex]
      : current.includes(optionIndex)
        ? current.filter(x => x !== optionIndex)
        : [...current, optionIndex];
    const nextAnswers = { ...answers, [questionId]: selected };
    setAnswers(nextAnswers);

    if (sessionId) {
      const previousSave = answerSaveQueues.current.get(questionId) || Promise.resolve();
      const nextSave = previousSave.catch(() => undefined).then(async () => {
        const { error } = await supabase.rpc("save_quiz_attempt_answer", {
          _session_id: sessionId,
          _question_id: questionId,
          _selected_indices: selected,
        });
        if (error) throw error;
      });
      answerSaveQueues.current.set(questionId, nextSave);
      void nextSave.catch(() => {
        // Remove a failed queue entry so a later explicit retry can save the
        // current answer instead of awaiting the same permanently rejected promise.
        if (answerSaveQueues.current.get(questionId) === nextSave) {
          answerSaveQueues.current.delete(questionId);
        }
        toast.error("La sauvegarde de votre réponse a échoué. Réessayez.");
      });
    }
  };

  const startAttempt = async () => {
    if (!user || !quiz || starting) return;
    setStarting(true);
    try {
      const { data, error } = await supabase.rpc("start_quiz_attempt", { _quiz_id: quiz.id });
      if (error) throw error;
      const session = data as { sessionId: string; expiresAt: string; serverNow: string; answers?: Record<string, number[]> };
      if (!session?.sessionId || !session.expiresAt || !session.serverNow) throw new Error("Le serveur n'a pas créé la session.");
      const serverNow = new Date(session.serverNow).getTime();
      const deadline = new Date(session.expiresAt).getTime();
      setSessionId(session.sessionId);
      autoSubmitTriggered.current = false;
      setAutoSubmitFailed(false);
      answerSaveQueues.current.clear();
      setAnswers(session.answers || {});
      setExpiresAt(deadline);
      setServerOffset(serverNow - Date.now());
      setRemainingSeconds(Math.max(0, Math.ceil((deadline - serverNow) / 1000)));
      setStarted(true);
    } catch (err: any) {
      toast.error(err.message || "Impossible de démarrer ce QCM.");
    } finally { setStarting(false); }
  };

  useEffect(() => {
    if (!started || !expiresAt) return;
    const tick = () => setRemainingSeconds(Math.max(0, Math.ceil((expiresAt - (Date.now() + serverOffset)) / 1000)));
    tick();
    const timer = window.setInterval(tick, 500);
    return () => window.clearInterval(timer);
  }, [started, expiresAt, serverOffset]);

  const handleFinish = useCallback(async () => {
    if (!user || !quiz || !sessionId || saving) return;
    setSaving(true);
    setAutoSubmitFailed(false);
    try {
      await Promise.all([...answerSaveQueues.current.values()]);
      const stillHasTime = expiresAt !== null && expiresAt > (Date.now() + serverOffset);
      if (stillHasTime) {
        for (const [questionId, selected] of Object.entries(answers)) {
          const { error: saveError } = await supabase.rpc("save_quiz_attempt_answer", {
            _session_id: sessionId,
            _question_id: questionId,
            _selected_indices: selected,
          });
          if (saveError) throw saveError;
        }
      }
      const { data, error } = await supabase.rpc("submit_quiz_attempt", {
        _quiz_id: quiz.id,
        _session_id: sessionId,
      });
      if (error) throw error;
      if (!data) throw new Error("Le serveur n'a retourné aucun résultat.");
      setResult(data as QuizResult);
      setShowResults(true);
      setAutoSubmitFailed(false);
      // A profile refresh must not hide a quiz result already committed by
      // the server or make the learner retry an already-submitted attempt.
      try {
        await refreshProfile();
      } catch {
        toast.error("Résultat enregistré. Le profil n'a pas pu être actualisé.");
      }
    } catch (err: any) {
      toast.error(err.message || "Impossible d'enregistrer votre tentative.");
      // Keep a retry action available even if the learner is not on the last question.
      setAutoSubmitFailed(true);
    } finally {
      setSaving(false);
    }
  }, [user, quiz, sessionId, saving, expiresAt, serverOffset, answers, refreshProfile]);

  useEffect(() => {
    if (started && sessionId && remainingSeconds === 0 && !showResults && !saving && !autoSubmitTriggered.current) {
      autoSubmitTriggered.current = true;
      void handleFinish();
    }
  }, [started, sessionId, remainingSeconds, showResults, saving, handleFinish]);

  if (loading) {
    return (
      <AppLayout>
        <div className="flex justify-center py-12">
          <div className="animate-spin w-8 h-8 border-4 border-primary border-t-transparent rounded-full" />
        </div>
      </AppLayout>
    );
  }

  if (!quiz) {
    return (
      <AppLayout>
        <div className="text-center py-12 text-muted-foreground">
          <p className="font-medium">QCM introuvable</p>
          <Link to="/quizzes" className="text-sm text-primary hover:underline">Retour aux QCM</Link>
        </div>
      </AppLayout>
    );
  }

  if (!started) {
    return (
      <AppLayout>
        <div className="max-w-2xl mx-auto space-y-6 animate-fade-in">
          <Link to="/quizzes" className="inline-flex items-center gap-2 text-sm text-muted-foreground hover:text-foreground">
            <ArrowLeft className="w-4 h-4" /> Retour
          </Link>
          <div className="bg-card rounded-xl border border-border p-8 shadow-soft text-center space-y-4">
            <h1 className="text-2xl font-bold text-foreground">{quiz.title}</h1>
            <p className="text-muted-foreground">{quiz.description}</p>
            <div className="flex items-center justify-center gap-6 text-sm text-muted-foreground">
              <span className="flex items-center gap-1"><Clock className="w-4 h-4" /> {quiz.duration} min</span>
              <span>{totalQ} questions</span>
              <span className={cn(
                "font-medium",
                quiz.difficulty === "easy" ? "text-success" : quiz.difficulty === "medium" ? "text-warning" : "text-destructive"
              )}>
                {quiz.difficulty === "easy" ? "Facile" : quiz.difficulty === "medium" ? "Moyen" : "Difficile"}
              </span>
            </div>
            {totalQ > 0 ? (
              <Button size="lg" onClick={startAttempt} disabled={starting}>{starting ? "Préparation..." : "Commencer le QCM"}</Button>
            ) : (
              <p className="text-muted-foreground">Ce QCM n'a pas encore de questions.</p>
            )}
          </div>
        </div>
      </AppLayout>
    );
  }

  if (showResults && result) {
    return (
      <AppLayout>
        <div className="max-w-2xl mx-auto space-y-6 animate-fade-in">
          <div className="bg-card rounded-xl border border-border p-8 shadow-soft text-center space-y-4">
            <div className={cn("w-20 h-20 rounded-full mx-auto flex items-center justify-center", result.percentage >= 70 ? "bg-success/10" : result.percentage >= 50 ? "bg-warning/10" : "bg-destructive/10")}>
              {result.percentage >= 70 ? <CheckCircle2 className="w-10 h-10 text-success" /> : result.percentage >= 50 ? <AlertCircle className="w-10 h-10 text-warning" /> : <XCircle className="w-10 h-10 text-destructive" />}
            </div>
            <h1 className="text-2xl font-bold text-foreground">Résultats</h1>
            <p className="text-4xl font-bold text-primary">{result.percentage}%</p>
            <p className="text-muted-foreground">{result.score}/{result.maxScore} points</p>
            <p className={cn("font-medium", result.percentage >= 70 ? "text-success" : result.percentage >= 50 ? "text-warning" : "text-destructive")}>
              {result.percentage >= 70 ? "Excellent ! 🎉" : result.percentage >= 50 ? "Pas mal, continuez ! 💪" : "Révisez et réessayez ! 📚"}
            </p>
            {result.xpAwarded > 0 && (
              <div className="inline-flex items-center gap-2 px-4 py-2 rounded-full bg-warning/10 border border-warning/20">
                <Zap className="w-5 h-5 text-warning" />
                <span className="font-bold text-warning">+{result.xpAwarded} XP</span>
              </div>
            )}
          </div>

          <div className="space-y-4">
            {result.review.map((q, i) => {
              const isCorrect = q.options.every(o => o.isCorrect === o.selected);
              return (
                <div key={q.questionId} className="bg-card rounded-xl border border-border p-5 shadow-soft">
                  <div className="flex items-start gap-3 mb-3">
                    {isCorrect ? <CheckCircle2 className="w-5 h-5 text-success shrink-0 mt-0.5" /> : <XCircle className="w-5 h-5 text-destructive shrink-0 mt-0.5" />}
                    <p className="font-medium text-foreground">Q{i + 1}. {q.text}</p>
                  </div>
                  <div className="space-y-2 ml-8">
                    {q.options.map((o, oi) => (
                      <div key={oi} className={cn(
                        "p-2.5 rounded-lg text-sm border",
                        o.isCorrect ? "bg-success/10 border-success/30 text-success" :
                        o.selected ? "bg-destructive/10 border-destructive/30 text-destructive" :
                        "border-border text-muted-foreground"
                      )}>
                        {o.text}
                      </div>
                    ))}
                  </div>
                  {q.explanation && (
                    <p className="text-sm text-muted-foreground mt-3 ml-8 p-3 bg-muted/50 rounded-lg">
                      💡 {q.explanation}
                    </p>
                  )}
                </div>
              );
            })}
          </div>

          <div className="flex gap-3">
            <Button variant="outline" onClick={() => { setStarted(false); setAnswers({}); setShowResults(false); setCurrentQ(0); setResult(null); }}>Réessayer</Button>
            <Link to="/quizzes"><Button>Retour aux QCM</Button></Link>
          </div>
        </div>
      </AppLayout>
    );
  }

  return (
    <AppLayout>
      <div className="max-w-2xl mx-auto space-y-6 animate-fade-in">
        <div className="flex items-center justify-between">
          <p className="text-sm text-muted-foreground">Question {currentQ + 1}/{totalQ}</p>
          <p className={cn("text-sm flex items-center gap-1 font-semibold", remainingSeconds <= 60 ? "text-destructive" : "text-muted-foreground")}><Clock className="w-4 h-4" /> {Math.floor(remainingSeconds / 60).toString().padStart(2,"0")}:{(remainingSeconds % 60).toString().padStart(2,"0")}</p>
        </div>
        <Progress value={progress} className="h-2" />

        <div className="bg-card rounded-xl border border-border p-6 shadow-soft space-y-5">
          <div className="flex items-center gap-2 text-xs text-muted-foreground">
            <span className={cn("px-2 py-0.5 rounded-full font-medium",
              question.difficulty === "easy" ? "bg-success/10 text-success" :
              question.difficulty === "medium" ? "bg-warning/10 text-warning" :
              "bg-destructive/10 text-destructive"
            )}>
              {question.difficulty === "easy" ? "Facile" : question.difficulty === "medium" ? "Moyen" : "Difficile"}
            </span>
            <span>{question.points} pts</span>
            <span>{question.type === "single" ? "Choix unique" : "Choix multiple"}</span>
          </div>

          <h2 className="text-lg font-semibold text-foreground">{question.text}</h2>

          <div className="space-y-2">
            {question.options.map((o, oi) => {
              const selected = (answers[question.id] || []).includes(oi);
              return (
                <button
                  key={oi}
                  onClick={() => toggleAnswer(question.id, oi, question.type)}
                  className={cn(
                    "w-full text-left p-4 rounded-lg border transition-all text-sm",
                    selected ? "border-primary bg-primary/10 text-foreground" : "border-border hover:border-primary/50 text-foreground"
                  )}
                >
                  {o.text}
                </button>
              );
            })}
          </div>
        </div>

        {autoSubmitFailed && (
          <div className="rounded-lg border border-destructive/30 bg-destructive/5 p-4 flex flex-col sm:flex-row sm:items-center sm:justify-between gap-3">
            <p className="text-sm text-destructive">
              L'enregistrement de votre tentative a échoué. Vérifiez votre connexion puis réessayez.
            </p>
            <Button onClick={() => { autoSubmitTriggered.current = true; void handleFinish(); }} disabled={saving}>
              {saving ? "Enregistrement..." : "Réessayer l'enregistrement"}
            </Button>
          </div>
        )}

        <div className="flex justify-between">
          <Button variant="outline" disabled={currentQ === 0} onClick={() => setCurrentQ(c => c - 1)}>Précédent</Button>
          {currentQ < totalQ - 1 ? (
            <Button onClick={() => setCurrentQ(c => c + 1)}>Suivant</Button>
          ) : (
            <Button onClick={() => { autoSubmitTriggered.current = true; void handleFinish(); }} disabled={saving}>
              {saving ? "Enregistrement..." : remainingSeconds <= 0 ? (autoSubmitFailed ? "Réessayer l'enregistrement" : "Temps écoulé") : "Terminer"}
            </Button>
          )}
        </div>
      </div>
    </AppLayout>
  );
}
