/* eslint-disable */
/**
 * Generated `api` utility.
 *
 * THIS CODE IS AUTOMATICALLY GENERATED.
 *
 * To regenerate, run `npx convex dev`.
 * @module
 */

import type * as apple from "../apple.js";
import type * as archive from "../archive.js";
import type * as catalog from "../catalog.js";
import type * as config from "../config.js";
import type * as credits from "../credits.js";
import type * as director from "../director.js";
import type * as editions from "../editions.js";
import type * as http from "../http.js";
import type * as jobs from "../jobs.js";
import type * as localArchive from "../localArchive.js";
import type * as matching from "../matching.js";
import type * as planning from "../planning.js";
import type * as synthesis from "../synthesis.js";
import type * as worker from "../worker.js";

import type {
  ApiFromModules,
  FilterApi,
  FunctionReference,
} from "convex/server";

declare const fullApi: ApiFromModules<{
  apple: typeof apple;
  archive: typeof archive;
  catalog: typeof catalog;
  config: typeof config;
  credits: typeof credits;
  director: typeof director;
  editions: typeof editions;
  http: typeof http;
  jobs: typeof jobs;
  localArchive: typeof localArchive;
  matching: typeof matching;
  planning: typeof planning;
  synthesis: typeof synthesis;
  worker: typeof worker;
}>;

/**
 * A utility for referencing Convex functions in your app's public API.
 *
 * Usage:
 * ```js
 * const myFunctionReference = api.myModule.myFunction;
 * ```
 */
export declare const api: FilterApi<
  typeof fullApi,
  FunctionReference<any, "public">
>;

/**
 * A utility for referencing Convex functions in your app's internal API.
 *
 * Usage:
 * ```js
 * const myFunctionReference = internal.myModule.myFunction;
 * ```
 */
export declare const internal: FilterApi<
  typeof fullApi,
  FunctionReference<any, "internal">
>;

export declare const components: {};
