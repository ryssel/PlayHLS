package Slim::Utils::Prefs; use Exporter 'import'; our @EXPORT=qw(preferences);
our %STORE; our $WRITES = 0;
sub preferences { bless { ns => $_[0] }, 'Slim::Utils::Prefs::NS' }
package Slim::Utils::Prefs::NS;
sub get { $Slim::Utils::Prefs::STORE{$_[0]{ns}}{$_[1]} }
sub set { $Slim::Utils::Prefs::WRITES++; $Slim::Utils::Prefs::STORE{$_[0]{ns}}{$_[1]} = $_[2] }
1;
