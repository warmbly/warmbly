import { Link } from "@tanstack/react-router";
import { TurnstileModal } from "@/components/captcha/TurnstileModal";
import AuthButton from "@/components/auth/button";
import { AuthField, AuthHeading } from "@/components/auth/fields";
import { AUTH_QUIET } from "@/components/auth/styles";
import { useResetPasswordForm } from "../hooks/useResetPasswordForm";

export default function ResetPasswordPage() {
    const { mail, setMail, captcha, pending, sent, onSubmit, onToken } = useResetPasswordForm();
    const back = <div className="mt-5"><Link to="/auth/login" className={AUTH_QUIET}>Back to sign in</Link></div>;

    if (sent) {
        return (
            <>
                <AuthHeading title="Check your email">
                    If <span className="font-medium text-slate-900 [overflow-wrap:anywhere]">{mail}</span> has an account, a link to choose a new
                    password is on its way.
                </AuthHeading>
                {back}
            </>
        );
    }

    return (
        <>
            <AuthHeading title="Reset your password">We'll email you a link to choose a new one.</AuthHeading>
            <form onSubmit={onSubmit} className="mt-[30px]">
                <AuthField
                    label="Work email"
                    type="email"
                    value={mail}
                    onChange={(e) => setMail(e.target.value)}
                    placeholder="name@company.com"
                    autoComplete="username"
                    autoFocus
                    required
                />
                <div className="mt-4"><AuthButton loading={pending}>Send reset link</AuthButton></div>
                <TurnstileModal visible={captcha} onToken={onToken} />
            </form>
            {back}
        </>
    );
}
