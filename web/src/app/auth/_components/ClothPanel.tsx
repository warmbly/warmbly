import { useEffect, useRef } from "react";

const IMAGE = "/backdrops/auth-folds.webp";
const WIDE = "(min-width: 900px)";
const AMPLITUDE = 0.62;
const SPEED = 0.7 * 2.1;

const VERTEX = "attribute vec2 p;varying vec2 v;void main(){v=vec2(p.x*.5+.5,.5-p.y*.5);gl_Position=vec4(p,0.,1.);}";
const FRAGMENT = `precision highp float;varying vec2 v;uniform sampler2D tex;uniform float t,a,pa,ia;
float wave(vec2 q){return .055*sin(q.x*4.2+q.y*1.5-t*.42)+.030*sin(q.x*8.6-q.y*2.3+t*.31+1.7)+.016*sin(q.x*15.+q.y*3.4-t*.55+.6);}
void main(){
 // Hung from the top: the cloth swings more the further down it is.
 float hang=a*mix(.38,1.,smoothstep(0.,1.,v.y));
 float d=wave(v)*hang, dx=(wave(v+vec2(.004,0.))-wave(v-vec2(.004,0.)))/.008*hang;
 vec2 q=v; q.x+=d; q.y+=.018*a*sin(v.x*5.-t*.36);
 q=(q-.5)*.84+.5;
 if(pa<ia)q.x=(q.x-.5)*pa/ia+.5; else q.y=(q.y-.5)*ia/pa+.5;
 vec3 c=texture2D(tex,q).rgb;
 // Brighter on the slopes facing the light, plus a wide patch of sun crossing the cloth.
 float sun=sin(v.x*2.6+v.y*1.9-t*.23)*.5+.5;
 c*=1.+dx*.34; c+=a*vec3(.050,.060,.068)*(sun*sun-.35);
 // Highlights roll off so they never burn out to the page's white.
 c-=max(c-.80,0.)*.62; c*=vec3(.985,1.,1.012);
 c+=(fract(sin(dot(gl_FragCoord.xy,vec2(12.9898,78.233)))*43758.5453)-.5)/160.;
 gl_FragColor=vec4(c,1.);}`;

function compile(gl: WebGLRenderingContext): WebGLProgram | null {
    const program = gl.createProgram();
    for (const [kind, source] of [[gl.VERTEX_SHADER, VERTEX], [gl.FRAGMENT_SHADER, FRAGMENT]] as const) {
        const shader = gl.createShader(kind);
        if (!shader) return null;
        gl.shaderSource(shader, source);
        gl.compileShader(shader);
        gl.attachShader(program, shader);
    }
    gl.linkProgram(program);
    return gl.getProgramParameter(program, gl.LINK_STATUS) ? program : null;
}

/** Moves the folds photo like hung cloth. Returns its cleanup; the still photo stays where it cannot run. */
function hangCloth(canvas: HTMLCanvasElement): () => void {
    const gl = canvas.getContext("webgl", { antialias: false, alpha: false, powerPreference: "low-power" });
    const program = gl && compile(gl);
    if (!gl || !program) return () => {};

    gl.useProgram(program);
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
    const position = gl.getAttribLocation(program, "p");
    gl.enableVertexAttribArray(position);
    gl.vertexAttribPointer(position, 2, gl.FLOAT, false, 0, 0);
    const uniform = (name: string) => gl.getUniformLocation(program, name);
    const time = uniform("t");
    const amplitude = uniform("a");
    const panelRatio = uniform("pa");
    const imageRatio = uniform("ia");

    let frame = 0;
    let previous = 0;
    let elapsed = 0;
    let swing = 0;
    let ready = false;

    const draw = (now: number) => {
        frame = 0;
        const { clientWidth: width, clientHeight: height } = canvas;
        if (!width || gl.isContextLost()) return;
        frame = requestAnimationFrame(draw);
        // 30fps is plenty at this speed.
        if (previous && now - previous < 30) return;
        const step = previous ? Math.min((now - previous) / 1000, 0.1) : 0;
        previous = now;
        if (canvas.width !== width || canvas.height !== height) {
            canvas.width = width;
            canvas.height = height;
            gl.viewport(0, 0, width, height);
        }
        swing += (AMPLITUDE - swing) * Math.min(1, step * 1.2);
        elapsed += step * SPEED;
        gl.uniform1f(panelRatio, width / height);
        gl.uniform1f(time, elapsed);
        gl.uniform1f(amplitude, swing);
        gl.drawArrays(gl.TRIANGLES, 0, 3);
        canvas.style.opacity = "1";
    };
    const start = () => {
        if (!ready || frame || document.hidden) return;
        previous = 0;
        frame = requestAnimationFrame(draw);
    };
    const onVisibility = () => {
        if (!document.hidden) return start();
        cancelAnimationFrame(frame);
        frame = 0;
    };

    const image = new Image();
    image.onload = () => {
        gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGB, gl.RGB, gl.UNSIGNED_BYTE, image);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
        gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
        gl.uniform1f(imageRatio, image.width / image.height);
        ready = true;
        start();
    };
    image.src = IMAGE;

    document.addEventListener("visibilitychange", onVisibility);
    return () => {
        image.onload = null;
        ready = false;
        cancelAnimationFrame(frame);
        document.removeEventListener("visibilitychange", onVisibility);
    };
}

/** The picture beside the auth forms. Wide screens only, and still for anyone who asked for less motion. */
export default function ClothPanel() {
    const ref = useRef<HTMLCanvasElement>(null);

    useEffect(() => {
        const wide = window.matchMedia(WIDE);
        const reduced = window.matchMedia("(prefers-reduced-motion: reduce)");
        let stop: (() => void) | undefined;
        const sync = () => {
            stop?.();
            stop = undefined;
            const canvas = ref.current;
            if (!canvas) return;
            canvas.style.opacity = "0";
            if (wide.matches && !reduced.matches) stop = hangCloth(canvas);
        };
        sync();
        wide.addEventListener("change", sync);
        reduced.addEventListener("change", sync);
        return () => {
            wide.removeEventListener("change", sync);
            reduced.removeEventListener("change", sync);
            stop?.();
        };
    }, []);

    return (
        <div aria-hidden className="sticky top-0 hidden h-dvh py-4 pr-4 min-[900px]:block">
            <div
                className="h-full overflow-hidden rounded-3xl bg-cover bg-center"
                style={{ backgroundColor: "#a9c4e6", backgroundImage: `url(${IMAGE})` }}
            >
                <canvas ref={ref} className="block h-full w-full opacity-0 transition-opacity duration-[1200ms]" />
            </div>
        </div>
    );
}
