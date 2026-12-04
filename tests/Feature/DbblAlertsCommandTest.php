<?php

namespace Tests\Feature;

use App\Notifications\DbblReconciliationDiscrepancyNotification;
use Illuminate\Foundation\Testing\RefreshDatabase;
use Illuminate\Notifications\AnonymousNotifiable;
use Illuminate\Support\Carbon;
use Illuminate\Support\Facades\Config;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Facades\Notification;
use Illuminate\Support\Facades\Schema;
use Tests\TestCase;

class DbblAlertsCommandTest extends TestCase
{
    use RefreshDatabase;

    protected function setUp(): void
    {
        parent::setUp();

        Config::set('services.dbbl.alert_email', 'finance@example.com');
        Config::set('services.dbbl.slack_webhook_url', 'https://hooks.slack.com/services/T000/B000/XXXX');
    }

    public function test_it_lists_recent_reconciliation_alerts_and_filters_by_batch_and_channel(): void
    {
        DB::table('reconciliation_alerts')->insert([
            [
                'batch_id' => 'BATCH-20261204',
                'channel' => 'mail',
                'recipient' => 'finance@example.com',
                'discrepancy_count' => 2,
                'status' => 'SENT',
                'discrepancies_payload' => json_encode([['txn_id' => 'TXN-101', 'diff_bdt' => 50]]),
                'channel_summary' => json_encode(['ROCKET' => ['mismatches' => 2]]),
                'error_message' => null,
                'sent_at' => now()->subHours(2),
                'created_at' => now()->subHours(2),
                'updated_at' => now()->subHours(2),
            ],
            [
                'batch_id' => 'BATCH-20261204',
                'channel' => 'slack',
                'recipient' => 'slack-webhook:***XXXX',
                'discrepancy_count' => 2,
                'status' => 'FAILED',
                'discrepancies_payload' => json_encode([['txn_id' => 'TXN-101', 'diff_bdt' => 50]]),
                'channel_summary' => json_encode(['ROCKET' => ['mismatches' => 2]]),
                'error_message' => 'cURL error 28: Connection timed out',
                'sent_at' => null,
                'created_at' => now()->subHour(),
                'updated_at' => now()->subHour(),
            ],
            [
                'batch_id' => 'BATCH-20261205',
                'channel' => 'mail',
                'recipient' => 'finance@example.com',
                'discrepancy_count' => 1,
                'status' => 'SENT',
                'discrepancies_payload' => json_encode([['txn_id' => 'TXN-205', 'diff_bdt' => -25]]),
                'channel_summary' => json_encode(['NEXUS' => ['mismatches' => 1]]),
                'error_message' => null,
                'sent_at' => now(),
                'created_at' => now(),
                'updated_at' => now(),
            ],
        ]);

        $this->artisan('dbbl:alerts --batch-id=BATCH-20261204 --channel=slack')
            ->expectsOutputToContain('BATCH-20261204')
            ->expectsOutputToContain('slack')
            ->expectsOutputToContain('FAILED')
            ->expectsOutputToContain('Connection timed out')
            ->assertExitCode(0);
    }

    public function test_it_retries_failed_mail_and_slack_alerts_with_stored_payload(): void
    {
        Notification::fake();

        DB::table('reconciliation_alerts')->insert([
            [
                'batch_id' => 'BATCH-RETRY-01',
                'channel' => 'mail',
                'recipient' => 'ops-audit@example.com',
                'discrepancy_count' => 1,
                'status' => 'FAILED',
                'discrepancies_payload' => json_encode([['txn_id' => 'TXN-501', 'diff_bdt' => 120.00]]),
                'channel_summary' => json_encode(['ROCKET' => ['count' => 1]]),
                'error_message' => 'SMTP timeout',
                'sent_at' => null,
                'created_at' => now()->subMinutes(30),
                'updated_at' => now()->subMinutes(30),
            ],
            [
                'batch_id' => 'BATCH-RETRY-01',
                'channel' => 'slack',
                'recipient' => 'slack-webhook:***XXXX',
                'discrepancy_count' => 1,
                'status' => 'FAILED',
                'discrepancies_payload' => json_encode([['txn_id' => 'TXN-501', 'diff_bdt' => 120.00]]),
                'channel_summary' => json_encode(['ROCKET' => ['count' => 1]]),
                'error_message' => 'HTTP 503',
                'sent_at' => null,
                'created_at' => now()->subMinutes(20),
                'updated_at' => now()->subMinutes(20),
            ],
            [
                'batch_id' => 'BATCH-RETRY-01',
                'channel' => 'mail',
                'recipient' => 'ops-audit@example.com',
                'discrepancy_count' => 1,
                'status' => 'SENT',
                'discrepancies_payload' => json_encode([['txn_id' => 'TXN-501', 'diff_bdt' => 120.00]]),
                'channel_summary' => json_encode(['ROCKET' => ['count' => 1]]),
                'error_message' => null,
                'sent_at' => now()->subMinutes(10),
                'created_at' => now()->subMinutes(10),
                'updated_at' => now()->subMinutes(10),
            ],
        ]);

        $this->artisan('dbbl:alerts --retry-failed --batch-id=BATCH-RETRY-01')
            ->expectsOutputToContain('Retried mail alert')
            ->expectsOutputToContain('Retried slack alert')
            ->expectsOutputToContain('Retry summary: 2 dispatched, 0 failed.')
            ->assertExitCode(0);

        Notification::assertSentTimes(DbblReconciliationDiscrepancyNotification::class, 2);

        Notification::assertSentTo(
            new AnonymousNotifiable(),
            DbblReconciliationDiscrepancyNotification::class,
            function (DbblReconciliationDiscrepancyNotification $notification, array $channels, object $notifiable) {
                $matchesBatch = $notification->batchId === 'BATCH-RETRY-01';
                $matchesDiscrepancies = count($notification->discrepancies) === 1
                    && ($notification->discrepancies[0]['txn_id'] ?? null) === 'TXN-501';

                if (in_array('mail', $channels, true)) {
                    $route = $notifiable->routes['mail'] ?? [];
                    return $matchesBatch && $matchesDiscrepancies && in_array('ops-audit@example.com', (array) $route, true);
                }

                if (in_array('slack', $channels, true)) {
                    $route = $notifiable->routes['slack'] ?? null;
                    return $matchesBatch && $matchesDiscrepancies && $route === 'https://hooks.slack.com/services/T000/B000/XXXX';
                }

                return false;
            }
        );
    }

    public function test_it_skips_failed_alerts_older_than_max_age_hours(): void
    {
        Notification::fake();
        Carbon::setTestNow(Carbon::create(2026, 12, 5, 0, 27, 0, 'Asia/Dhaka'));

        try {
            DB::table('reconciliation_alerts')->insert([
                [
                    'batch_id' => 'BATCH-AGE-OLD',
                    'channel' => 'mail',
                    'recipient' => 'finance@example.com',
                    'discrepancy_count' => 1,
                    'status' => 'FAILED',
                    'discrepancies_payload' => json_encode([['txn_id' => 'TXN-OLD-1', 'diff_bdt' => 75]]),
                    'channel_summary' => json_encode(['NEXUS' => ['count' => 1]]),
                    'error_message' => 'SMTP timeout',
                    'sent_at' => null,
                    'created_at' => now()->subHours(30),
                    'updated_at' => now()->subHours(30),
                ],
                [
                    'batch_id' => 'BATCH-AGE-FRESH',
                    'channel' => 'mail',
                    'recipient' => 'finance@example.com',
                    'discrepancy_count' => 1,
                    'status' => 'FAILED',
                    'discrepancies_payload' => json_encode([['txn_id' => 'TXN-FRESH-1', 'diff_bdt' => 150]]),
                    'channel_summary' => json_encode(['ROCKET' => ['count' => 1]]),
                    'error_message' => 'Temporary mail failure',
                    'sent_at' => null,
                    'created_at' => now()->subHours(4),
                    'updated_at' => now()->subHours(4),
                ],
            ]);

            $this->artisan('dbbl:alerts --retry-failed --max-age-hours=24')
                ->expectsOutputToContain('older than 24h window')
                ->expectsOutputToContain('Retried mail alert')
                ->expectsOutputToContain('Retry summary: 1 dispatched, 1 skipped, 0 failed.')
                ->assertExitCode(0);

            Notification::assertSentTimes(DbblReconciliationDiscrepancyNotification::class, 1);
            Notification::assertSentTo(
                new AnonymousNotifiable(),
                DbblReconciliationDiscrepancyNotification::class,
                fn (DbblReconciliationDiscrepancyNotification $notification) => $notification->batchId === 'BATCH-AGE-FRESH'
            );
        } finally {
            Carbon::setTestNow();
        }
    }

    public function test_it_skips_failed_alerts_reaching_max_attempts(): void
    {
        if (!Schema::hasColumn('reconciliation_alerts', 'retry_count')) {
            $this->markTestSkipped('retry_count column is not present on reconciliation_alerts.');
        }

        Notification::fake();

        DB::table('reconciliation_alerts')->insert([
            [
                'batch_id' => 'BATCH-MAX-EXHAUSTED',
                'channel' => 'slack',
                'recipient' => 'slack-webhook:***XXXX',
                'discrepancy_count' => 2,
                'status' => 'FAILED',
                'retry_count' => 5,
                'discrepancies_payload' => json_encode([['txn_id' => 'TXN-EXH-1', 'diff_bdt' => 200]]),
                'channel_summary' => json_encode(['NEXUSPAY' => ['count' => 2]]),
                'error_message' => 'HTTP 503',
                'sent_at' => null,
                'created_at' => now()->subHours(2),
                'updated_at' => now()->subHours(2),
            ],
            [
                'batch_id' => 'BATCH-MAX-ELIGIBLE',
                'channel' => 'slack',
                'recipient' => 'slack-webhook:***XXXX',
                'discrepancy_count' => 1,
                'status' => 'FAILED',
                'retry_count' => 2,
                'discrepancies_payload' => json_encode([['txn_id' => 'TXN-ELG-1', 'diff_bdt' => 90]]),
                'channel_summary' => json_encode(['ROCKET' => ['count' => 1]]),
                'error_message' => 'HTTP 502',
                'sent_at' => null,
                'created_at' => now()->subHour(),
                'updated_at' => now()->subHour(),
            ],
        ]);

        $this->artisan('dbbl:alerts --retry-failed --max-attempts=5')
            ->expectsOutputToContain('reached max attempts (5/5)')
            ->expectsOutputToContain('Retried slack alert')
            ->expectsOutputToContain('Retry summary: 1 dispatched, 1 skipped, 0 failed.')
            ->assertExitCode(0);

        Notification::assertSentTimes(DbblReconciliationDiscrepancyNotification::class, 1);
        Notification::assertSentTo(
            new AnonymousNotifiable(),
            DbblReconciliationDiscrepancyNotification::class,
            fn (DbblReconciliationDiscrepancyNotification $notification) => $notification->batchId === 'BATCH-MAX-ELIGIBLE'
        );

        $eligibleRow = DB::table('reconciliation_alerts')->where('batch_id', 'BATCH-MAX-ELIGIBLE')->first();
        $this->assertSame(3, (int) $eligibleRow->retry_count);
    }

    public function test_it_rejects_invalid_channel_option(): void
    {
        $this->artisan('dbbl:alerts --channel=sms')
            ->expectsOutputToContain("Invalid --channel 'sms'")
            ->assertExitCode(1);
    }
}
