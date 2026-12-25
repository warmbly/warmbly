import { useMutation } from "@tanstack/react-query";
import { startEmailSignIn, verifyEmailSignIn } from "../../client/auth/emailSignIn";

export function useStartEmailSignIn() {
    return useMutation({ mutationFn: startEmailSignIn });
}

export function useVerifyEmailSignIn() {
    return useMutation({ mutationFn: verifyEmailSignIn });
}
