<?php

namespace App\Console\Commands;

use App\Notifications\DbblReconciliationDiscrepancyNotification;
use Carbon\Carbon;
use Illuminate\Console\Command;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Notification;
use Illuminate\Support\Facades\Schema;

class DbblAlertsCommand extends Command
{
    protected $signature = 'dbbl:alerts
        {--limit=20 : Number of recent alert audit records to list}
        {--batch-id= : Filter or retry alerts for a specific reconciliation batch ID}
        {--channel= : Filter or retry a specific channel (mail or slack)}
        {--retry-failed : Re-dispatch alerts with status FAILED}
        {--max-age-hours= : Skip FAILED alerts older than this many hours (default from config or 24)}
        {--max-attempts= : Skip FAILED alerts with retry_count greater than or equal to this value (default from config or 5)}';

    protected $description = 'List recent DBBL reconciliation alerts and retry failed mail or slack alerts';

    public function handle(): int
    {
        $limit = max(1, (int) $this->option('limit'));
        $batchId = trim((string) ($this->option('batch-id') ?? ''));
        $channel = strtolower(trim((string) ($this->option('channel') ?? '')));
        $retryFailed = (bool) $this->option('retry-failed');

        if ($channel !== '' && !in_array($channel, ['mail', 'slack'], true)) {
            $this->error("Invalid --channel '{$channel}'. Supported channels are: mail, slack.");
            return self::FAILURE;
        }

        if ($retryFailed) {
            $maxAgeHours = $this->option('max-age-hours') !== null && $this->option('max-age-hours') !== ''
                ? max(1, (int) $this->option('max-age-hours'))
                : max(1, (int) config('services.dbbl.alert_retry_max_age_hours', 24));

            $maxAttempts = $this->option('max-attempts') !== null && $this->option('max-attempts') !== ''
                ? max(1, (int) $this->option('max-attempts'))
                : max(1, (int) config('services.dbbl.alert_retry_max_attempts', 5));

            return $this->retryFailedAlerts(
                batchId: $batchId !== '' ? $batchId : null,
                channel: $channel !== '' ? $channel : null,
                maxAgeHours: $maxAgeHours,
                maxAttempts: $maxAttempts
            );
        }

        return $this->listRecentAlerts(
            limit: $limit,
            batchId: $batchId !== '' ? $batchId : null,
            channel: $channel !== '' ? $channel : null
        );
    }

    private function listRecentAlerts(int $limit, ?string $batchId, ?string $channel): int
    {
        $query = DB::table('reconciliation_alerts')
            ->orderByDesc('id')
            ->limit($limit);

        if ($batchId !== null) {
            $query->where('batch_id', $batchId);
        }

        if ($channel !== null) {
            $query->where('channel', $channel);
        }

        $rows = $query->get();

        if ($rows->isEmpty()) {
            $this->info('No DBBL reconciliation alert records matched.');
            return self::SUCCESS;
        }

        $hasRetryCount = Schema::hasColumn('reconciliation_alerts', 'retry_count');

        $tableRows = $rows->map(function ($row) use ($hasRetryCount) {
            $entry = [
                $row->id,
                $row->batch_id,
                $row->channel,
                $row->recipient ?? '-',
                $row->discrepancy_count,
                $row->status,
            ];

            if ($hasRetryCount) {
                $entry[] = (int) ($row->retry_count ?? 0);
            }

            $entry[] = $row->sent_at ?? '-';
            $entry[] = $row->error_message ? mb_strimwidth((string) $row->error_message, 0, 50, '...') : '-';

            return $entry;
        })->all();

        $headers = ['ID', 'Batch ID', 'Channel', 'Recipient', 'Discrepancies', 'Status'];
        if ($hasRetryCount) {
            $headers[] = 'Retries';
        }
        $headers[] = 'Sent At';
        $headers[] = 'Error';

        $this->table($headers, $tableRows);

        return self::SUCCESS;
    }

    private function retryFailedAlerts(?string $batchId, ?string $channel, int $maxAgeHours, int $maxAttempts): int
    {
        $query = DB::table('reconciliation_alerts')
            ->where('status', 'FAILED')
            ->orderBy('id');

        if ($batchId !== null) {
            $query->where('batch_id', $batchId);
        }

        if ($channel !== null) {
            $query->where('channel', $channel);
        }

        $failedRows = $query->get();

        if ($failedRows->isEmpty()) {
            $this->info('No FAILED DBBL reconciliation alerts found to retry.');
            return self::SUCCESS;
        }

        $cutoff = Carbon::now('Asia/Dhaka')->subHours($maxAgeHours);
        $hasRetryCount = Schema::hasColumn('reconciliation_alerts', 'retry_count');
        $hasLastRetryAt = Schema::hasColumn('reconciliation_alerts', 'last_retry_at');

        $retriedCount = 0;
        $skippedCount = 0;
        $failures = 0;

        foreach ($failedRows as $row) {
            $attempts = $hasRetryCount ? (int) ($row->retry_count ?? 0) : 0;
            if ($attempts >= $maxAttempts) {
                $skippedCount++;
                $this->line("Skipped alert #{$row->id} (batch {$row->batch_id}): reached max attempts ({$attempts}/{$maxAttempts}).");
                continue;
            }

            $referenceTimeRaw = $row->created_at ?? null;
            if ($referenceTimeRaw !== null && $referenceTimeRaw !== '') {
                $createdAt = Carbon::parse($referenceTimeRaw, 'Asia/Dhaka');
                if ($createdAt->lt($cutoff)) {
                    $skippedCount++;
                    $this->line("Skipped alert #{$row->id} (batch {$row->batch_id}): older than {$maxAgeHours}h window.");
                    continue;
                }
            }

            $discrepancies = json_decode((string) ($row->discrepancies_payload ?? '[]'), true);
            if (!is_array($discrepancies)) {
                $discrepancies = [];
            }

            $channelSummary = json_decode((string) ($row->channel_summary ?? '[]'), true);
            if (!is_array($channelSummary)) {
                $channelSummary = [];
            }

            $notification = new DbblReconciliationDiscrepancyNotification(
                batchId: (string) $row->batch_id,
                discrepancies: $discrepancies,
                channelSummary: $channelSummary
            );

            try {
                if ($row->channel === 'mail') {
                    $recipient = $row->recipient ?: config('services.dbbl.alert_email');
                    if (empty($recipient)) {
                        throw new \RuntimeException('No mail recipient available on failed alert record or config.');
                    }

                    $addresses = array_values(array_filter(array_map('trim', explode(',', (string) $recipient))));
                    Notification::route('mail', $addresses)->notifyNow($notification);
                } elseif ($row->channel === 'slack') {
                    $webhookUrl = config('services.dbbl.slack_webhook_url');
                    if (!is_string($webhookUrl) || $webhookUrl === '') {
                        throw new \RuntimeException('Slack webhook URL is not configured in services.dbbl.slack_webhook_url.');
                    }

                    Notification::route('slack', $webhookUrl)->notifyNow($notification);
                } else {
                    $skippedCount++;
                    $this->warn("Skipping unsupported alert channel '{$row->channel}' on record #{$row->id}.");
                    continue;
                }

                $updates = ['updated_at' => Carbon::now('Asia/Dhaka')];
                if ($hasRetryCount) {
                    $updates['retry_count'] = $attempts + 1;
                }
                if ($hasLastRetryAt) {
                    $updates['last_retry_at'] = Carbon::now('Asia/Dhaka');
                }
                DB::table('reconciliation_alerts')->where('id', $row->id)->update($updates);

                $retriedCount++;
                $this->info("Retried {$row->channel} alert #{$row->id} (batch {$row->batch_id})");
            } catch (\Throwable $e) {
                $updates = ['updated_at' => Carbon::now('Asia/Dhaka')];
                if ($hasRetryCount) {
                    $updates['retry_count'] = $attempts + 1;
                }
                if ($hasLastRetryAt) {
                    $updates['last_retry_at'] = Carbon::now('Asia/Dhaka');
                }
                DB::table('reconciliation_alerts')->where('id', $row->id)->update($updates);

                $failures++;
                $this->error("Failed retrying alert #{$row->id} ({$row->channel}): {$e->getMessage()}");
            }
        }

        $this->newLine();
        $this->line("Retry summary: {$retriedCount} dispatched, {$skippedCount} skipped, {$failures} failed.");

        return $failures > 0 ? self::FAILURE : self::SUCCESS;
    }
}
