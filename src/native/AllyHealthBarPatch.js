// Appended to shipped EnemyHPBar.js; retain its widget, GAS listeners and cleanup.
(() => {
    if (!/(?:^|\s)-PBZRogue(?=\s|$)/i.test(UE.KismetSystemLibrary.GetCommandLine()))
        return;
    const prototype = exports.enemyHPBarMixinInterface.prototype;
    const originalFriendly = prototype.checkIsFriendly;
    const originalMaterial = prototype.applyFactionBarMaterial;
    const originalCombat = prototype.isSelfInCombat;
    const originalReady = prototype.ReadyToUpdateVis;
    const originalRefresh = prototype.refreshVisibility;
    function owned(widget) {
        const actor = widget.SelfActor;
        return actor && UE.KismetSystemLibrary.IsValid(actor) && actor.ActorHasTag("PBZRogue.AllyHealthBar");
    }
    prototype.checkIsFriendly = function () {
        // Native friendly classification also requires CharacterType.NPC. Purchased
        // combat actors must not acquire that gameplay tag just to select a UI style.
        return owned(this) ? true : originalFriendly.call(this);
    };
    prototype.applyFactionBarMaterial = function () {
        if (!owned(this))
            return originalMaterial.call(this);
        // The native HideFullHealth callback skips writing a restored full bar.
        // Owned bars use its AlwaysShow fill path in every user settings mode.
        this.currentMode = UE.EPBZMonsterHealthBarMode.AlwaysShow;
        const hpBar = this.HPBar;
        if (!hpBar || !UE.KismetSystemLibrary.IsValid(hpBar))
            return;
        const material = this.resolveFriendlyMaterial(hpBar);
        if (!material || !hpBar.ImageBar)
            return;
        const currentMid = hpBar.MID_Bar;
        if (currentMid && currentMid.Parent === material)
            return;
        if (currentMid)
            this.enemyBarMaterial = currentMid.Parent;
        const mid = UE.KismetMaterialLibrary.CreateDynamicMaterialInstance(hpBar, material, "AllyHealthBar");
        if (!mid)
            return;
        hpBar.MID_Bar = mid;
        hpBar.ImageBar.SetBrushFromMaterial(mid);
        // Native snapshot also resets the trailing animation; it reads Health/Max,
        // never fills a wounded recruit, restored checkpoint or rebuilt widget to 1.
        this.snapHealthBarToCurrentAttributes();
    };
    prototype.isSelfInCombat = function () {
        // This is only the healthbar's visibility predicate: never add AI.State.Combat
        // or change the actor's AI. Native death/force-hide guards still take priority.
        return owned(this) || originalCombat.call(this);
    };
    prototype.ReadyToUpdateVis = function (visible) {
        if (owned(this))
            visible = !this.isDead();
        return originalReady.call(this, visible);
    };
    prototype.refreshVisibility = function () {
        // Native settings-change delegates call here after assigning currentMode.
        // Keep their registration/EndPlay removal, overriding only purchased allies.
        if (owned(this))
            this.currentMode = UE.EPBZMonsterHealthBarMode.AlwaysShow;
        return originalRefresh.call(this);
    };
})();
