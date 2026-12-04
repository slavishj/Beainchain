# Beainchain
Brainchain family word chain

## Turn wait time and email alerts

Apply `brainchain_turn_waiting_email.sql` in the BrainChain Supabase SQL Editor after `brainchain_turn_response.sql`. Deploy the updated `brainchain-push.ts` to the existing `brainchain-push` Edge Function. Email delivery requires the Supabase function secrets `RESEND_API_KEY` and `EMAIL_FROM`; `EMAIL_FROM` must be an address authorized by the Resend account. Players then enable **Email Turn Alerts** in Profile. The app uses each player's verified account email and sends an alert only for turns that start after they enable it.
