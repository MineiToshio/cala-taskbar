import type { MetadataRoute } from 'next';
import { origin } from '@/site';

export const dynamic = 'force-static';

export default function robots(): MetadataRoute.Robots {
  return {
    rules: { userAgent: '*', allow: '/', disallow: '/ingest/' },
    sitemap: `${origin}/sitemap.xml`,
  };
}
