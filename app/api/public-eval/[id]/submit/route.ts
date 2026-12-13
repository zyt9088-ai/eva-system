import { NextResponse } from "next/server";
import { createClient } from "@/lib/supabase/server";
import { supabaseAdmin } from "@/lib/supabase/admin";
import { normalizeEmail } from "@/lib/text-utils";

export async function POST(
  request: Request,
  { params }: { params: Promise<{ id: string }> }
) {
  const { id } = await params;
  const body = await request.json();
  const { evaluatorIndex, evaluations } = body ?? {};

  if (typeof evaluatorIndex !== "number" || !evaluations) {
    return NextResponse.json({ error: "Invalid payload" }, { status: 400 });
  }

  // Identity check against the caller's real session — this is what
  // actually stops someone from submitting an evaluation under a different
  // committee member's name; supabaseAdmin below only does the privileged
  // write once this has passed.
  const supabase = await createClient();
  const {
    data: { user },
  } = await supabase.auth.getUser();

  if (!user?.email) {
    return NextResponse.json({ error: "Not authenticated" }, { status: 401 });
  }

  const { data: evaluation, error: fetchError } = await supabase
    .from("evaluations")
    .select("status, evaluators (email)")
    .eq("id", id)
    .maybeSingle();

  if (fetchError || !evaluation) {
    return NextResponse.json({ error: "Evaluation not found" }, { status: 404 });
  }

  // Case and stray spaces don't count: Azure may report the account as
  // "Name.Surname@mngdp.com" while the evaluator was typed in lower case.
  const matchedEvaluator = (evaluation.evaluators as any[])?.[evaluatorIndex];
  if (!matchedEvaluator || normalizeEmail(matchedEvaluator.email) !== normalizeEmail(user.email)) {
    return NextResponse.json({ error: "Forbidden" }, { status: 403 });
  }

  if (evaluation.status === "APPROVED") {
    return NextResponse.json({ error: "Evaluation already approved" }, { status: 409 });
  }

  // The merge happens in the database under a row lock, so two evaluators
  // submitting at the same moment can't overwrite each other's entry the way
  // read-modify-write here used to. The function also moves the request to
  // EVALUATED once every evaluator has submitted.
  const { data: newStatus, error: updateError } = await supabaseAdmin.rpc("submit_evaluator_entry", {
    p_evaluation_id: id,
    p_index: evaluatorIndex,
    p_entry: {
      evals: evaluations,
      timestamp: new Date().toISOString(),
      declaration: "تم الإقرار إلكترونياً",
    },
  });

  if (updateError) {
    return NextResponse.json({ error: "Failed to save evaluation" }, { status: 500 });
  }

  // Approved between the check above and the locked write: nothing was saved.
  if (newStatus === "APPROVED") {
    return NextResponse.json({ error: "Evaluation already approved" }, { status: 409 });
  }

  return NextResponse.json({ success: true });
}
