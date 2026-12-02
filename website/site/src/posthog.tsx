import { analyticsScript } from './posthog.mjs';

export function PostHogAnalytics({ analyticsKey }: { analyticsKey: string }) {
  return <script id="cala-analytics" dangerouslySetInnerHTML={{ __html: analyticsScript(analyticsKey) }} />;
}
