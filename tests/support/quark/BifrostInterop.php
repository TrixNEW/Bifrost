<?php

namespace bifrost\interop;

use quark\event\Listener;
use quark\event\player\PlayerJoinEvent;
use quark\inventory\VirtualInventory;
use quark\item\VanillaItems;
use quark\plugin\PluginBase;
use quark\scheduler\ClosureTask;

/**
 * Empties the player's inventory on join and shortly after opens an editable virtual container holding one diamond, for
 * Bifrost's Quark integration test.
 * @main bifrost\interop\Main
 * @api 6.0.0
 * @name BifrostInterop
 */
class Main extends PluginBase implements Listener{
	public function onEnable() : void{
		$this->getServer()->getPluginManager()->registerEvents($this, $this);
	}

	public function onJoin(PlayerJoinEvent $event) : void{
		$player = $event->getPlayer();
		$player->getInventory()->clearAll();
		$this->getScheduler()->scheduleDelayedTask(new ClosureTask(function() use ($player) : void{
			if(!$player->isConnected()){
				return;
			}
			$inventory = VirtualInventory::create(9, "interop", $this);
			$inventory->setEditable();
			$inventory->setItem(0, VanillaItems::DIAMOND());
			$inventory->open($player);
		}), 10);
	}
}
