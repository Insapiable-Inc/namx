module namx.dsp.constants;

// Knob bounds and defaults from the existing registry.
struct ParameterRange
{
    double minimum;
    double maximum;
    double initial;
}

enum gain = ParameterRange(-20.0, 20.0, 0.0);
enum eq_band = ParameterRange(-12.0, 12.0, 0.0);
enum gate_thresh = ParameterRange(-100.0, -20.0, -70.0);
enum gate_attack = ParameterRange(0.1, 50.0, 1.0);
enum gate_release = ParameterRange(10.0, 1000.0, 100.0);
enum comp_thresh = ParameterRange(-60.0, 0.0, -20.0);
enum comp_ratio = ParameterRange(1.0, 20.0, 4.0);
enum comp_attack = ParameterRange(0.1, 100.0, 10.0);
enum comp_release = ParameterRange(10.0, 1000.0, 100.0);
enum comp_makeup = ParameterRange(0.0, 24.0, 0.0);
enum chorus_rate = ParameterRange(0.1, 5.0, 1.0);
enum chorus_depth = ParameterRange(0.0, 100.0, 50.0);
enum chorus_mix = ParameterRange(0.0, 100.0, 50.0);
enum flanger_rate = ParameterRange(0.05, 2.0, 0.3);
enum flanger_depth = ParameterRange(0.0, 100.0, 50.0);
enum flanger_feedback = ParameterRange(-99.0, 99.0, 0.0);
enum flanger_mix = ParameterRange(0.0, 100.0, 50.0);
enum phaser_rate = ParameterRange(0.1, 10.0, 0.4);
enum phaser_depth = ParameterRange(0.0, 100.0, 50.0);
enum phaser_feedback = ParameterRange(0.0, 90.0, 0.0);
enum phaser_mix = ParameterRange(0.0, 100.0, 50.0);
enum tremolo_rate = ParameterRange(0.5, 15.0, 5.0);
enum tremolo_depth = ParameterRange(0.0, 100.0, 50.0);
enum delay_time = ParameterRange(20.0, 3000.0, 250.0);
enum double delay_right_time_default = 375.0;
enum delay_feedback = ParameterRange(0.0, 90.0, 40.0);
enum delay_mix = ParameterRange(0.0, 100.0, 30.0);
enum reverb_room = ParameterRange(0.0, 100.0, 50.0);
enum reverb_damping = ParameterRange(0.0, 100.0, 50.0);
enum reverb_width = ParameterRange(0.0, 100.0, 100.0);
enum reverb_mix = ParameterRange(0.0, 100.0, 30.0);
enum wah_sens = ParameterRange(0.0, 100.0, 70.0);
enum wah_res = ParameterRange(0.0, 100.0, 60.0);
enum wah_mix = ParameterRange(0.0, 100.0, 100.0);
enum nam_input = ParameterRange(-20.0, 20.0, 0.0);
enum nam_output = ParameterRange(-20.0, 20.0, 0.0);
enum ir_level = ParameterRange(-20.0, 20.0, 0.0);
enum drive = ParameterRange(0.0, 100.0, 25.0);
enum drive_tone = ParameterRange(0.0, 100.0, 55.0);
enum drive_level = ParameterRange(-20.0, 20.0, 6.0);
enum volume_pos = ParameterRange(0.0, 100.0, 100.0);
enum volume_mid = ParameterRange(-40.0, 0.0, -12.0);
enum eq_bass_freq = ParameterRange(40.0, 500.0, 250.0);
enum eq_mid_freq = ParameterRange(200.0, 2500.0, 1000.0);
enum eq_hi_mid_freq = ParameterRange(800.0, 8000.0, 3000.0);
enum eq_treble_freq = ParameterRange(1500.0, 12000.0, 4000.0);
enum low_cut = ParameterRange(20.0, 500.0, 20.0);
enum high_cut = ParameterRange(2000.0, 20000.0, 20000.0);
enum delay_cross = ParameterRange(0.0, 100.0, 0.0);
enum double delay_low_cut_max = 1000.0;
enum double delay_high_cut_min = 1000.0;
enum delay_sat = ParameterRange(0.0, 100.0, 0.0);
enum delay_mod = ParameterRange(0.0, 100.0, 0.0);
enum double reverb_pre_delay_sync_max = 2000.0;
enum reverb_pre_delay = ParameterRange(0.0, 250.0, 0.0);
enum double reverb_low_cut_max = 1000.0;
enum double reverb_high_cut_min = 1000.0;
enum flanger_range = ParameterRange(0.0, 100.0, 100.0);
enum wah_position = ParameterRange(0.0, 100.0, 50.0);

// Supported host rates; model/WAV metadata may allow a different range.
enum minimumSampleRateHz = 8000;
enum maximumSampleRateHz = 384000;
