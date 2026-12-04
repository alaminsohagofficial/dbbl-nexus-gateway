<?php

use Illuminate\Support\Facades\Schedule;

Schedule::command('dbbl:alerts --retry-failed --max-age-hours=24 --max-attempts=5')
    ->timezone('Asia/Dhaka')
    ->everyFifteenMinutes()
    ->withoutOverlapping(10)
    ->appendOutputTo(storage_path('logs/dbbl-alert-retries.log'));
