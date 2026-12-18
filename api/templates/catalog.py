if "." in __package__:
    from ..schemas import TemplateBlueprint, TemplateSlotSpec
else:
    from schemas import TemplateBlueprint, TemplateSlotSpec


def slot(role, low, high, overlay="none", motion="none", layout="fullscreen"):
    return dict(role=role, min_ms=low, max_ms=high, suggested_overlay=overlay,
                suggested_motion=motion, layout=layout)


def blueprint(key, name, category, description, hook, beat, tags, slots, *, carousel=False, aspect="9:16"):
    return TemplateBlueprint(
        template_id=key, name=name, format="carousel" if carousel else "video",
        category=category, description=description, target_aspect=aspect,
        hook_window_ms=hook, default_beat_ms=beat, recommended_dna_tags=tags,
        slots=[TemplateSlotSpec(slot_index=i, **spec) for i, spec in enumerate(slots)],
    )


CATALOG = [
    blueprint(
        "founder_hot_take", "Founder Hot Take", "Business",
        "Open on a disputed claim. Pin the product above the speaker and isolate one metric.",
        1500, 1800, ["founder_direct", "fast", "clean_bold"], [
            slot("hook", 900, 1500, "headline_card", "punch_in"),
            slot("product_proof", 1600, 2600, "callout_card", "none", "top_overlay"),
            slot("metric", 1400, 2200, "stat_badge", "slow_zoom_in", "top_overlay"),
            slot("implication", 1500, 2400, "none", "punch_in"),
            slot("cta", 1000, 1700, "callout_card"),
        ]),
    blueprint(
        "deadpan_storytime", "Deadpan Storytime", "Comedy",
        "Keep the talking head steady. Flash a reaction at each reversal, then hold the silence.",
        2200, 2500, ["dry_deadpan", "minimal_sub"], [
            slot("hook", 1400, 2200),
            slot("talking_head_setup", 2500, 4200),
            slot("first_reaction", 800, 1100, "meme_popup", "none", "pip_corner"),
            slot("escalation", 2000, 3400, "none", "slow_zoom_in"),
            slot("reveal_reaction", 900, 1300, "meme_popup", "punch_in", "top_overlay"),
            slot("silent_hold", 1200, 2000),
        ]),
    blueprint(
        "aesthetic_micro_montage", "Aesthetic Micro Montage", "Lifestyle",
        "Match textures across cuts. Use a single line of small editorial serif captions.",
        1200, 1100, ["luxury_minimal", "editorial_serif"], [
            slot("hook", 800, 1200, "none", "slow_zoom_in"),
            slot("texture", 800, 1000),
            slot("gesture", 900, 1200, "none", "pan_lr"),
            slot("match_cut", 800, 1100),
            slot("light_detail", 900, 1200),
            slot("wide_reveal", 1100, 1400, "none", "slow_zoom_out"),
        ]),
    blueprint(
        "split_screen_breakdown", "Split Screen Breakdown", "Education",
        "Use a 50/50 split with evidence above and creator below. Finish on the verdict.",
        1800, 2400, ["founder_direct", "balanced"], [
            slot("hook", 1200, 1800, "headline_card", "none", "split_screen"),
            slot("evidence", 2200, 3600, "none", "none", "split_screen"),
            slot("detail", 1800, 3000, "callout_card", "slow_zoom_in", "split_screen"),
            slot("comparison", 2000, 3200, "stat_badge", "none", "split_screen"),
            slot("verdict", 1400, 2200, "none", "punch_in"),
        ]),
    blueprint(
        "day_in_life_sprint", "Day in the Life Sprint", "Vlog",
        "Cut on hand movement in POV. Use camera shutter transitions at each location change.",
        1100, 1200, ["fast", "camera_roll", "camera_shutter"], [
            slot("hook", 800, 1100, "headline_card"),
            slot("morning_pov", 900, 1400, "sticker"),
            slot("commute", 800, 1200, "none", "pan_lr"),
            slot("workspace_arrival", 900, 1500, "sticker"),
            slot("task_detail", 800, 1200, "none", "punch_in"),
            slot("evening_reset", 1300, 1900, "none", "slow_zoom_out"),
        ]),
    blueprint(
        "myth_vs_reality", "Myth vs Reality", "Education",
        "State the myth in bold type. Show the failed test, the fix and a rule to remember.",
        1600, 1500, ["clean_bold", "fast"], [
            slot("myth", 1000, 1600, "headline_card", "punch_in"),
            slot("prediction", 900, 1400, "callout_card"),
            slot("counterexample", 1000, 1600, "none", "punch_in"),
            slot("actual_result", 1500, 2300, "stat_badge", "none", "top_overlay"),
            slot("takeaway", 1800, 2800, "callout_card"),
        ]),
    blueprint(
        "contrarian_essay_5", "Contrarian Essay", "Opinion",
        "Challenge a familiar rule, give three independent proofs and close with a dare.",
        1900, 3400, ["founder_direct", "clean_bold"], [
            slot("hook", 1200, 1900, "headline_card"),
            slot("evidence_data", 3000, 4800, "stat_badge"),
            slot("evidence_example", 2800, 4400, "callout_card", "none", "top_overlay"),
            slot("evidence_counterfactual", 3200, 5000, "callout_card"),
            slot("punchline_cta", 1800, 3200, "headline_card"),
        ], carousel=True, aspect="4:5"),
    blueprint(
        "founder_playbook_7", "Founder Playbook", "Business",
        "Promise one outcome. Walk through five actions with a real example, then offer a checklist.",
        2000, 3800, ["founder_direct", "text_card"], [
            slot("hook", 1400, 2000, "headline_card"),
            slot("identify_problem", 3000, 4500, "callout_card"),
            slot("select_metric", 3100, 4800, "stat_badge"),
            slot("design_test", 3500, 5500, "callout_card"),
            slot("run_example", 3600, 5600, "none", "none", "top_overlay"),
            slot("evaluate_results", 3200, 5000, "stat_badge"),
            slot("save_checklist", 3000, 4500, "headline_card"),
        ], carousel=True, aspect="4:5"),
    blueprint(
        "photo_dump_story_6", "Photo Dump Story", "Lifestyle",
        "Pair candid photos with two-word captions. Echo the opening image in the final frame.",
        1600, 2100, ["luxury_minimal", "camera_roll", "minimal_sub"], [
            slot("cover", 1000, 1600, "headline_card"),
            slot("establish_place", 1800, 3000, "none", "pan_lr"),
            slot("small_detail", 1400, 2200, "none", "slow_zoom_in"),
            slot("candid", 1600, 2600, "sticker"),
            slot("turning_point", 1800, 2800, "callout_card"),
            slot("visual_callback", 2000, 3200, "none", "slow_zoom_out"),
        ], carousel=True),
    blueprint(
        "before_after_teardown_5", "Before / After Teardown", "Design",
        "Compare identical crops, annotate the friction, then show the change and measured impact.",
        2000, 3200, ["clean_bold", "balanced"], [
            slot("comparison_hook", 1400, 2000, "headline_card", "none", "split_screen"),
            slot("before", 2400, 3600, "callout_card"),
            slot("diagnosis", 3000, 4800, "callout_card", "slow_zoom_in"),
            slot("after", 2500, 4000, "none", "slow_zoom_out"),
            slot("impact", 2600, 4200, "stat_badge"),
        ], carousel=True, aspect="4:5"),
]
