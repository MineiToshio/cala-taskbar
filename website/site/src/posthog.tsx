'use client';

import { useEffect } from 'react';
import type { PostHog } from 'posthog-js';

declare global {
  interface Window {
    posthog?: PostHog;
  }
}

export function PostHogAnalytics() {
  useEffect(() => {
    const key = process.env.NEXT_PUBLIC_POSTHOG_KEY;
    if (!key) return;

    let active = true;
    void import('posthog-js').then(({ default: posthog }) => {
      if (!active || window.posthog) return;
      posthog.init(key, {
        api_host: '/ingest',
        ui_host: 'https://us.posthog.com',
        persistence: 'memory',
        person_profiles: 'identified_only',
        autocapture: false,
        disable_session_recording: true,
        capture_pageview: true,
        capture_pageleave: false,
        disable_surveys: true,
      });
      window.posthog = posthog;
    });

    return () => { active = false; };
  }, []);

  return null;
}
