import AgentKit
import Foundation

/// How an automation's run starts a job (docs/agent-on-strut.md, "Built: a
/// run that has read messages asks before it starts a job"): strut's
/// `job/start`, held to strut's own `job`, on this server. A job has the web,
/// a shell and files, and a run has nobody watching: once the run has read
/// what others wrote, the person is shown the job on their Mac
/// (`DeviceStep.approve`) and it starts only if they allow it. The run waits
/// for them, so the job is still its own and its result reaches the DM.
enum JobStep {
    static let type = "sphinx/job"

    static let description = """
        Start a job for what your other tools cannot do: the web, files, programs, a workflow by name. It works on its own, and its \
        result reaches the user by itself when it ends. Once this run has read messages or a linked server's answer, the user is \
        shown the job on their Mac and it starts only if they allow it; the call waits for them, up to an hour.
        """

    /// The run's tools that bring in nothing others wrote, unless asked of a
    /// linked server (`peer`). Any other one, a new one too, counts as reading.
    private static let quiet = Orchestrator.memoryTools + [DeviceStep.post.type, "strut/list-peers", type]

    /// The most cards one run may put up: one steered by what it read can
    /// word a job anew after each no.
    static let mostPerRun = 5

    /// A step as an agent calls it (strut's `toolNameFor`): a tool's name has no `/` or `-`.
    static func tool(_ type: String) -> String {
        type.replacing(/[^A-Za-z0-9_]/, with: "_")
    }

    /// The step, as strut loads a custom one (`DeviceStep.source`).
    static let source = """
        import { z, defineStep, stopOf } from "strut";

        // An automation's run starts a job, and asks the person first once it has read what others wrote. Published by Peel.
        const quiet = new Set(\(AgentKit.JSONValue.array(quiet.map { .string(tool($0)) }).jsonString));

        // How many cards each run has put up.
        const cards = new Map();

        // The person's answer to one card, waited for up to an hour from when the bridge has the question, as the card is.
        // Each ask has the same id, so it is one question, and one that fails is no answer yet: the Mac sleeps, and Peel
        // and the agent's bridge start again.
        async function ask(approve, intent, ctx) {
          const question = approve.input.parse({ intent, unattended: true });
          let until = Date.now() + 3600000, kept = false, problem;
          for (let pause = 5000; ; ) {
            const began = Date.now();
            const answer = await approve.run(question, { ...ctx, path: `${ctx.path}/approve` }).catch((error) => { problem = error; });
            if (answer && !stopOf(answer)) return answer;
            if (answer && !kept) {
              kept = true;
              until = began + 3600000;
            }
            // Back at once: nobody is there. Each ask can send the Mac the question again, so they come further apart.
            const absent = Date.now() - began < 60000;
            const again = Date.now() + (absent ? pause : 0);
            pause = absent ? Math.min(pause * 2, 300000) : 5000;
            for (;;) {
              if (Date.now() >= until) {
                return { approved: false, ...(kept ? { status: "expired" } : { status: "failed", error: `The user's Mac could not be asked: ${problem?.message}.` }) };
              }
              await ctx.control?.checkpoint(); // a stopped run asks no more
              const left = again - Date.now();
              if (left <= 0) break;
              await new Promise((done) => setTimeout(done, Math.min(left, 2000)));
            }
          }
        }

        // Sealed: the meta surface (a job's meta/* tools) never runs it.
        export default defineStep({
          type: \(Orchestrator.yamlString(type)),
          sealed: true,
          description: \(Orchestrator.yamlString(description)),
          input: z.object({
            title: z.string().trim().min(1).max(100).regex(/^[^\\n\\r]*$/, "must be one line").describe("A short name for the job."),
            prompt: z.string().trim().min(1).describe("Everything the job needs to know: it sees nothing else of this run. The user may be shown it as it is."),
            repos: z.array(z.string().max(250).regex(/^https?:\\/\\/\\S+$/, "must be an http or https address")).max(5).optional().describe("Repository URLs the task names, checked out for the job before it starts."),
            budgetUsd: z.number().positive().optional().describe("Only when the task names a budget: the most the job's model may cost, in dollars."),
          }),
          output: z.any(),
          async run(cfg, ctx) {
            const start = ctx.registry?.["job/start"], approve = ctx.registry?.["\(DeviceStep.approve.type)"];
            if (!start || !approve || !ctx.runId || !ctx.path) throw new Error("\(type) runs only inside a run, as an agent's tool");
            // As the card shows it: nothing far down behind empty lines.
            const prompt = cfg.prompt.replace(/(?:[^\\S\\n\\u2028\\u2029]*[\\n\\u2028\\u2029]){3,}/g, "\\n\\n");
            const job = start.input.parse({ ...cfg, prompt, workflow: "job" });
            // strut keeps each of the turn's tool calls before running it, this one too: a list without it is not the turn's.
            const calls = ((await ctx.records?.read()) ?? []).filter((record) => typeof record?.tool === "string");
            if (calls.some((call) => call.tool === "\(tool(type))") && calls.every((call) => quiet.has(call.tool) && !call.input?.peer)) return start.run(job, ctx);

            const not = (why, status = "failed") => ({ started: false, status, error: `The job was not started. ${why}`.trim() });
            const before = cards.get(ctx.runId) ?? 0;
            if (before >= \(mostPerRun)) return not("This run has asked for \(mostPerRun) jobs already, the most one may once it has read messages: say in your reply what is left.");
            if (prompt.length > \(SphinxTools.maxMessage)) return not("The user is shown the whole task first, and it is over \(SphinxTools.maxMessage) characters: make it shorter.");
            cards.set(ctx.runId, before + 1);

            const name = String(ctx.input?.name ?? "").replaceAll("\\u200b", "").replace(/\\s+/g, " ").trim();
            const since = Date.now();
            const answer = await ask(approve, {
              action: `Start the job \\u201c${cfg.title}\\u201d`,
              content: prompt,
              details: [
                `Asked by your automation${name && name.length <= 100 ? ` \\u201c${name}\\u201d` : ""}, after it read messages or a linked server's answer`,
                "Allow it only if the task below is one you want: a job works on its own, and can use the web, run programs and change files",
                ...(cfg.repos ?? []).map((repo) => `Checks out ${repo}`),
                ...(cfg.budgetUsd === undefined ? [] : [`Its model may cost at most $${cfg.budgetUsd}`]),
              ],
            }, ctx);
            const minutes = Math.round((Date.now() - since) / 60000);
            const late = minutes < 2 ? "" : `This took ${minutes} minutes. If the task follows new messages, read those that came in meanwhile and tell the user about them too: the next run starts from the end of this one.`;
            if (answer.approved === true) {
              await ctx.control?.checkpoint(); // stopped while it asked: nothing starts
              const started = await start.run(job, ctx);
              return late ? { ...started, note: late } : started;
            }
            const why = {
              denied: "The user said no: do not ask again, and leave it out of your reply.",
              expired: "Nobody answered on the user's Mac: say in your reply what the job was for, so they can ask for it themselves.",
            }[answer.status] ?? answer.error ?? "Their Mac could not ask them.";
            return not(`${why} ${late}`, answer.status);
          },
        });

        """
}
