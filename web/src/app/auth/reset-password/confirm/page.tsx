import { Link } from "@tanstack/react-router";
import { TurnstileModal } from "@/components/captcha/TurnstileModal";
import AuthButton from "@/components/auth/button";
import { AuthField, AuthHeading, PasswordStrength } from "@/components/auth/fields";
import { AUTH_QUIET } from "@/components/auth/styles";
import { useResetPasswordConfirmForm } from "../../hooks/useResetPasswordConfirmForm";

export default function ResetPasswordConfirmPage() {
    const { isValidToken, password, setPassword, password2, setPassword2, captcha, pending, onSubmit, onToken } = useResetPasswordConfirmForm();
    const back = <Link to="/auth/login" className={AUTH_QUIET}>Back to sign in</Link>;

    if (!isValidToken) {
        return (
            <>
                <AuthHeading title="This link has expired">
                    Each reset link works once, for a limited time, and stops working when the password changes.
                </AuthHeading>
                <div className="mt-6 flex flex-wrap gap-x-[22px] gap-y-2">
                    <Link to="/auth/reset-password" className={AUTH_QUIET}>Request a new link</Link>
                    {back}
                </div>
            </>
        );
    }

    return (
        <>
            <AuthHeading title="Choose a new password">You'll sign in with it next, on every device.</AuthHeading>
            <form onSubmit={onSubmit} className="mt-[30px]">
                <div className="space-y-[18px]">
                    <AuthField
                        label="New password"
                        type="password"
                        value={password}
                        onChange={(e) => setPassword(e.target.value)}
                        placeholder="Enter new password"
                        autoComplete="new-password"
                        autoFocus
                        required
                    >
                        <PasswordStrength password={password} />
                    </AuthField>
                    <AuthField
                        label="Confirm password"
                        type="password"
                        value={password2}
                        onChange={(e) => setPassword2(e.target.value)}
                        placeholder="Confirm new password"
                        autoComplete="new-password"
                        required
                    />
                </div>
                <div className="mt-4"><AuthButton loading={pending}>Reset password</AuthButton></div>
                <TurnstileModal visible={captcha} onToken={onToken} />
            </form>
            <div className="mt-5">{back}</div>
        </>
    );
}
