import type { MetadataRoute } from 'next';
import { alternateLanguages, homePaths, legalPaths, locales, origin } from '@/site';

export const dynamic = 'force-static';

export default function sitemap(): MetadataRoute.Sitemap {
  return [homePaths, ...Object.values(legalPaths)].flatMap((paths) => {
    const languages = Object.fromEntries(
      Object.entries(alternateLanguages(paths)).map(([lang, path]) => [lang, `${origin}${path}`]),
    );
    return locales.map((locale) => ({
      url: `${origin}${paths[locale]}`,
      alternates: { languages },
    }));
  });
}
