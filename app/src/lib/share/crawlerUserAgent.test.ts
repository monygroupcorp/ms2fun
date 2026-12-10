import { describe, expect, it } from 'vitest'
import { isCrawlerUserAgent } from './crawlerUserAgent'

describe('isCrawlerUserAgent', () => {
  it('matches the named social-preview and search crawler UAs', () => {
    const uas = [
      'Twitterbot/1.0',
      'facebookexternalhit/1.1 (+http://www.facebook.com/externalhit_uatext.php)',
      'Slackbot-LinkExpanding 1.0 (+https://api.slack.com/robots)',
      'Mozilla/5.0 (compatible; Discordbot/2.0; +https://discordapp.com)',
      'LinkedInBot/1.0 (compatible; Mozilla/5.0; +http://www.linkedin.com)',
      'WhatsApp/2.23.20.0',
      'TelegramBot (like TwitterBot)',
      'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)',
      'Mozilla/5.0 (compatible; bingbot/2.0; +http://www.bing.com/bingbot.htm)',
    ]
    for (const ua of uas) expect(isCrawlerUserAgent(ua)).toBe(true)
  })

  it('matches a self-declared crawler not on the named list via the generic fallback', () => {
    expect(isCrawlerUserAgent('SomeNicheSocialPreviewBot/1.0')).toBe(true)
    expect(isCrawlerUserAgent('research-crawler/3.2')).toBe(true)
    expect(isCrawlerUserAgent('AcmeSpider')).toBe(true)
  })

  it('is case-insensitive', () => {
    expect(isCrawlerUserAgent('TWITTERBOT/1.0')).toBe(true)
    expect(isCrawlerUserAgent('googleBOT')).toBe(true)
  })

  it('does not match an ordinary browser UA', () => {
    expect(
      isCrawlerUserAgent(
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
          'Chrome/120.0.0.0 Safari/537.36',
      ),
    ).toBe(false)
    expect(
      isCrawlerUserAgent(
        'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 ' +
          '(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1',
      ),
    ).toBe(false)
  })

  it('treats a missing header as not a crawler — fail toward the fast path', () => {
    expect(isCrawlerUserAgent(null)).toBe(false)
    expect(isCrawlerUserAgent(undefined)).toBe(false)
    expect(isCrawlerUserAgent('')).toBe(false)
  })
})
