import { readFile } from 'node:fs/promises';
import { ImageResponse } from 'next/og';
import type { getPageImage } from '@/lib/source';

const fonts = Promise.all(
  ([500, 700] as const).map(async (weight) => ({
    name: 'Inter',
    weight,
    data: await readFile(
      `${process.cwd()}/node_modules/@fontsource/inter/files/inter-latin-${weight}-normal.woff`,
    ),
  })),
);

export async function renderPageImage({ title, section, image }: ReturnType<typeof getPageImage>) {
  const { slug, label, color } = section;
  const cover = await readFile(`${process.cwd()}/assets/og/${slug}.jpg`, 'base64');
  const fontSize = title.length <= 15 ? 86 : title.length <= 27 ? 76 : 66;

  return new ImageResponse(
    <div
      style={{
        display: 'flex',
        flexDirection: 'column',
        width: '100%',
        height: '100%',
        padding: '68px 74px',
        backgroundImage: `url(data:image/jpeg;base64,${cover})`,
        color: '#0f172a',
        fontFamily: 'Inter',
        fontWeight: 700,
      }}
    >
      <div style={{ display: 'flex', alignItems: 'center', fontSize: 36, letterSpacing: '-1.6px' }}>
        <svg width="37" height="39" viewBox="185 108 520 538" fill="none" style={{ marginRight: 13 }}>
          <path
            d="M222.805 644.772L186.274 108.881L704.5 451.158L484.5 451.158L245.5 196.158L444 463.5L222.805 644.772Z"
            fill="currentColor"
          />
        </svg>
        Warmbly
        <span style={{ marginLeft: 9, color: '#64748b', fontWeight: 500 }}>Docs</span>
      </div>
      <div style={{ display: 'flex', flexDirection: 'column', justifyContent: 'center', flex: 1 }}>
        <div
          style={{
            display: 'flex',
            alignItems: 'center',
            color,
            fontSize: 23,
            textTransform: 'uppercase',
            letterSpacing: '3px',
            marginBottom: 21,
          }}
        >
          <div style={{ width: 42, height: 4, backgroundColor: color, marginRight: 16 }} />
          {label}
        </div>
        <div
          style={{
            width: 660,
            marginLeft: -4,
            fontSize,
            letterSpacing: '-0.045em',
            lineHeight: 1.06,
            textWrap: 'balance',
            lineClamp: 4,
          }}
        >
          {title}
        </div>
      </div>
    </div>,
    { width: image.width, height: image.height, fonts: await fonts },
  );
}
