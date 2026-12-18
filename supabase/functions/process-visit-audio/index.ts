import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function jsonResponse(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  try {
    const authHeader = req.headers.get("Authorization");
    if (!authHeader?.startsWith("Bearer ")) {
      return jsonResponse({ error: "Sign-in required" }, 401);
    }

    const token = authHeader.slice("Bearer ".length);
    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const publishableKey =
      Deno.env.get("SUPABASE_ANON_KEY") ??
      Deno.env.get("SUPABASE_PUBLISHABLE_KEY") ??
      (() => {
        const keys = Deno.env.get("SUPABASE_PUBLISHABLE_KEYS");
        if (!keys) return undefined;
        try {
          return JSON.parse(keys).default;
        } catch {
          return undefined;
        }
      })();

    const openAiKey = Deno.env.get("OPENAI_API_KEY");
    if (!supabaseUrl || !publishableKey || !openAiKey) {
      return jsonResponse({ error: "Server configuration is incomplete" }, 500);
    }

    // User-scoped client: database and Storage RLS run as the signed-in user.
    const supabase = createClient(supabaseUrl, publishableKey, {
      global: { headers: { Authorization: `Bearer ${token}` } },
      auth: { persistSession: false, autoRefreshToken: false },
    });

    const { data: userData, error: userError } = await supabase.auth.getUser(token);
    if (userError || !userData.user) {
      return jsonResponse({ error: "Invalid or expired session" }, 401);
    }

    const body = await req.json();
    // care_visits.id is bigint in the live database; older setups used uuid.
    // Accept either, sent as a number or a string.
    const visitId = body?.visit_id == null ? null : String(body.visit_id);
    const storagePath = body?.storage_path;

    if (
      visitId === null ||
      typeof storagePath !== "string" ||
      !/^(\d{1,19}|[0-9a-f-]{36})$/i.test(visitId)
    ) {
      return jsonResponse({ error: "visit_id and storage_path are required" }, 400);
    }

    // Enforce path ownership even before attempting Storage access.
    const expectedPrefix = `${userData.user.id}/`;
    if (!storagePath.startsWith(expectedPrefix) || storagePath.includes("..")) {
      return jsonResponse({ error: "Invalid storage path" }, 403);
    }

    const { data: visit, error: visitError } = await supabase
      .from("care_visits")
      .select("id, user_id, status")
      .eq("id", visitId)
      .single();

    if (visitError || !visit || visit.user_id !== userData.user.id) {
      return jsonResponse({ error: "Visit not found" }, 404);
    }
    if (visit.status === "approved") {
      return jsonResponse({ error: "Approved visits cannot be reprocessed" }, 409);
    }

    const { data: audioBlob, error: downloadError } = await supabase
      .storage
      .from("visit-audio")
      .download(storagePath);

    if (downloadError || !audioBlob) {
      return jsonResponse({ error: "Could not access uploaded audio" }, 400);
    }
    if (audioBlob.size > 15 * 1024 * 1024) {
      return jsonResponse({ error: "Audio file exceeds 15 MB" }, 413);
    }

    // 1) Transcribe the completed recording.
    const audioFile = new File([audioBlob], "visit-note.m4a", {
      type: audioBlob.type || "audio/mp4",
    });
    const transcriptionForm = new FormData();
    transcriptionForm.append("file", audioFile);
    transcriptionForm.append(
      "model",
      Deno.env.get("AI_TRANSCRIPTION_MODEL") ?? "gpt-transcribe",
    );

    const transcriptionResponse = await fetch(
      "https://api.openai.com/v1/audio/transcriptions",
      {
        method: "POST",
        headers: { Authorization: `Bearer ${openAiKey}` },
        body: transcriptionForm,
      },
    );

    if (!transcriptionResponse.ok) {
      const detail = await transcriptionResponse.text();
      console.error("Transcription provider error:", detail);
      return jsonResponse({ error: "Transcription failed" }, 502);
    }

    const transcription = await transcriptionResponse.json();
    const transcript = transcription.text;
    if (typeof transcript !== "string" || !transcript.trim()) {
      return jsonResponse({ error: "No speech was recognised" }, 422);
    }

    // 2) Produce a cautious, factual draft. Never invent missing observations.
    const summaryPrompt = `
You are formatting a care worker's dictated visit note into a draft record.
Use ONLY facts explicitly present in the transcript.
Do not diagnose, infer a person's condition, assess risk, recommend treatment,
change medication, or decide safeguarding outcomes.
If a field is not mentioned, say so in uncertainties rather than guessing.
Keep wording neutral, respectful and concise.
Return JSON only with this exact shape:
{
  "summary": "string",
  "tasks_completed": ["string"],
  "follow_up": ["string"],
  "uncertainties": ["string"]
}
A follow_up item may only repeat an explicit action or concern in the transcript.
If none are stated, return an empty array.
Transcript:
${transcript}
`;

    const summaryResponse = await fetch(
      "https://api.openai.com/v1/chat/completions",
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${openAiKey}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          model: Deno.env.get("AI_SUMMARY_MODEL") ?? "gpt-4.1-mini",
          temperature: 0.1,
          response_format: { type: "json_object" },
          messages: [
            {
              role: "system",
              content: "You format factual care notes. You do not provide clinical advice.",
            },
            { role: "user", content: summaryPrompt },
          ],
        }),
      },
    );

    if (!summaryResponse.ok) {
      const detail = await summaryResponse.text();
      console.error("Summary provider error:", detail);
      return jsonResponse({ error: "AI summary generation failed" }, 502);
    }

    const summaryPayload = await summaryResponse.json();
    const content = summaryPayload?.choices?.[0]?.message?.content;
    let summary: unknown;
    try {
      summary = JSON.parse(content);
    } catch {
      return jsonResponse({ error: "AI returned an unreadable summary" }, 502);
    }

    // Save as a draft only. The worker must review it before approval.
    const { error: updateError } = await supabase
      .from("care_visits")
      .update({
        transcript,
        ai_summary: summary,
        audio_storage_path: storagePath,
        status: "draft",
      })
      .eq("id", visitId);

    if (updateError) {
      console.error("Visit update error:", updateError.message);
      return jsonResponse({ error: "Could not save the draft" }, 500);
    }

    return jsonResponse({
      visit_id: visitId,
      transcript,
      summary,
      status: "draft",
      requires_human_review: true,
    });
  } catch (error) {
    console.error("Unexpected function error:", error);
    return jsonResponse({ error: "Unexpected server error" }, 500);
  }
});
