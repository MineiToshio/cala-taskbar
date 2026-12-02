// Serialized into the document head so even a click during startup can be sent.
function startAnalytics(apiKey) {
  const distinctId = crypto.randomUUID();

  function capture(event, properties) {
    void fetch('/ingest/i/v0/e/', {
      method: 'POST',
      credentials: 'omit',
      keepalive: true,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        api_key: apiKey,
        event,
        distinct_id: distinctId,
        properties: {
          $current_url: location.href,
          $referrer: document.referrer || '$direct',
          $process_person_profile: false,
          ...properties,
        },
      }),
    }).catch(() => {});
  }

  document.addEventListener('click', event => {
    const link = event.target.closest?.('[data-download]');
    if (link) capture('download_clicked', {
      locale: document.documentElement.lang,
      placement: link.closest('section[id]')?.id,
    });
  }, { capture: true });
  capture('$pageview');
}

export function analyticsScript(key) {
  const safeKey = JSON.stringify(key).replaceAll('<', '\\u003c');
  return `(${startAnalytics.toString()})(${safeKey});`;
}
