import DiffReviewerTest

def main : IO UInt32 := do
  let ok ← DiffReviewerTest.run (DiffReviewerTest.Platform.all ++ DiffReviewerTest.Server.all ++
    DiffReviewerTest.Workers.all ++ DiffReviewerTest.Side.all ++ DiffReviewerTest.EvalClient.all ++
    DiffReviewerTest.Safety.all ++ DiffReviewerTest.Rubrics.all ++
    DiffReviewerTest.Calibration.all ++ DiffReviewerTest.Style.all ++
    DiffReviewerTest.Validity.all ++ DiffReviewerTest.Fanout.all ++
    DiffReviewerTest.Editor.all ++
    DiffReviewerTest.Incremental.all ++ DiffReviewerTest.GitRubrics.all ++
    DiffReviewerTest.Oidc.all ++ DiffReviewerTest.Inbox.all ++
    DiffReviewerTest.AgentVerdict.all ++ DiffReviewerTest.Interdiff.all ++
    DiffReviewerTest.Runs.all ++ DiffReviewerTest.TakeOver.all ++
    DiffReviewerTest.NoteReplies.all ++
    DiffReviewerTest.AgentNotes.all ++ DiffReviewerTest.Subagents.all ++
    DiffReviewerTest.PostActions.all ++
    DiffReviewerTest.Concerns.all ++ DiffReviewerTest.Eval.all ++ DiffReviewerTest.Build.all ++
    DiffReviewerTest.Discovery.all ++ DiffReviewerTest.Stats.all)
  return if ok then 0 else 1