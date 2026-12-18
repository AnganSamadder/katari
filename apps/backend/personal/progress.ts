import { rm } from "node:fs/promises";
import { join } from "node:path";
import { z } from "zod";
import { DirectorError } from "../convex/director";
import { SynthesisError } from "../convex/synthesis";
import { LocalError } from "./book";
import { ChatGPTAuthError } from "./chatgpt";
import { PlanError } from "./inference";
import { check, privateFile } from "./series";
import { privateDirectory, save } from "./storage";

export async function loadData<T>(path: string, schema: z.ZodType<T>) {
  try {
    return schema.parse(JSON.parse(await privateFile(path)));
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code !== "ENOENT")
      throw new LocalError("Could not verify the saved session. Restore the private copy.");
  }
}

export function session(folder: string, editionID: string) {
  const dir = join(folder, editionID),
    pending = join(dir, "pending.json");
  const hold = () => loadData(pending, z.enum(["cast", "direction", "research", "audition", "review"]));
  const clear = () => rm(pending);
  return {
    dir,
    hold,
    clear,
    // The result must be durably checkpointed *inside* the operation. An
    // interrupted POST is never automatically retried on the next launch.
    async perform<T>(stage: NonNullable<Awaited<ReturnType<typeof hold>>>, action: () => Promise<T>) {
      await privateDirectory(dir);
      check(!(await hold()), "Check provider usage, then run reconcile before resuming this series.");
      await save(pending, JSON.stringify(stage));
      try {
        const answer = await action();
        await clear();
        return answer;
      } catch (e) {
        if (
          e instanceof ChatGPTAuthError ||
          (e instanceof PlanError && e.rejected) ||
          (e instanceof SynthesisError && e.rejected) ||
          (e instanceof DirectorError && e.code === "rejected")
        )
          await clear();
        throw e;
      }
    },
  };
}
