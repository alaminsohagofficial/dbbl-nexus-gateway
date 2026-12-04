<?php

use Illuminate\Database\Migrations\Migration;
use Illuminate\Database\Schema\Blueprint;
use Illuminate\Support\Facades\Schema;

return new class extends Migration
{
    public function up(): void
    {
        Schema::table('reconciliation_alerts', function (Blueprint $table) {
            if (!Schema::hasColumn('reconciliation_alerts', 'retry_count')) {
                $table->unsignedInteger('retry_count')->default(0)->after('status');
            }

            if (!Schema::hasColumn('reconciliation_alerts', 'last_retry_at')) {
                $table->timestamp('last_retry_at')->nullable()->after('sent_at');
            }
        });
    }

    public function down(): void
    {
        Schema::table('reconciliation_alerts', function (Blueprint $table) {
            if (Schema::hasColumn('reconciliation_alerts', 'last_retry_at')) {
                $table->dropColumn('last_retry_at');
            }

            if (Schema::hasColumn('reconciliation_alerts', 'retry_count')) {
                $table->dropColumn('retry_count');
            }
        });
    }
};
