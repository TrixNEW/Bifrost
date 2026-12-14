<?php

namespace bifrost\interop;

use pocketmine\network\mcpe\protocol\NetworkStackLatencyPacket;
use quark\entity\Human;
use quark\entity\Location;
use quark\event\Listener;
use quark\event\entity\EntityDamageByEntityEvent;
use quark\event\player\PlayerJoinEvent;
use quark\event\player\PlayerMoveEvent;
use quark\event\player\PlayerQuitEvent;
use quark\inventory\VirtualInventory;
use quark\item\VanillaItems;
use quark\player\Player;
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
		$listener = getenv("BIFROST_BENCHMARK") === "1" ? new LatencyListener($this) : $this;
		$this->getServer()->getPluginManager()->registerEvents($listener, $this);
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

final class LatencyListener implements Listener{
	private array $moves = [];

	public function __construct(private Main $plugin){}
	/** @var array<int, Human> */
	private array $targets = [];

	private function mark(Player $player, int $value) : void{
		$player->getNetworkSession()->sendDataPacket(NetworkStackLatencyPacket::response($value), true);
	}

	public function onJoin(PlayerJoinEvent $event) : void{
		$player = $event->getPlayer();
		$location = Location::fromObject($player->getPosition()->add(0, 0, 2), $player->getWorld());
		$target = new Human($location, $player->getSkin());
		$target->setCanSaveWithChunk(false);
		$target->setHasGravity(false);
		$target->spawnToAll();
		$player->getInventory()->clearAll();
		$this->moves[$player->getId()] = 0;
		$this->targets[$player->getId()] = $target;
		$this->mark($player, $target->getId());
	}

	public function onMove(PlayerMoveEvent $event) : void{
		$player = $event->getPlayer();
		if(isset($this->targets[$player->getId()])){
			if(++$this->moves[$player->getId()] === 50 + $player->getId() % 100){
				$inventory = VirtualInventory::create(9, "interop", $this->plugin);
				$inventory->setEditable();
				$inventory->setItem(0, VanillaItems::DIAMOND());
				$inventory->open($player);
			}
			$this->mark($player, 0x100000000 + (int) $event->getTo()->yaw);
		}
	}

	public function onAttack(EntityDamageByEntityEvent $event) : void{
		$player = $event->getDamager();
		if($player instanceof Player && ($this->targets[$player->getId()] ?? null) === $event->getEntity()){
			$event->cancel();
			$this->mark($player, 0x200000000 + (int) $player->getLocation()->yaw);
		}
	}

	public function onQuit(PlayerQuitEvent $event) : void{
		$id = $event->getPlayer()->getId();
		if(isset($this->targets[$id])){
			$server = $event->getPlayer()->getServer();
			$server->getLogger()->info("Benchmark snapshot: " . $server->getTicksPerSecondAverage() . " TPS, " . $server->getTickUsageAverage() . "% tick usage, " . memory_get_peak_usage(true) . " peak PHP bytes");
			$this->targets[$id]->flagForDespawn();
			unset($this->targets[$id], $this->moves[$id]);
		}
	}
}
